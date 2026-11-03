# frozen_string_literal: true

require 'test/unit'
require 'fluent/test'
require 'fluent/test/driver/output'
require 'fluent/plugin/out_dynatrace_radiant'
require 'socket'
require 'timeout'
require 'tempfile'
require 'openssl'

class DynatraceRadiantRobustnessTest < Test::Unit::TestCase
  TOKEN = 'test-token-never-log-this'

  class FakeAgent
    attr_reader :bodies, :finishes
    attr_accessor :start_error, :request_error

    def initialize(status = 204, body = '', delay: 0)
      @status = status
      @body = body
      @bodies = []
      @started = false
      @finishes = 0
      @delay = delay
    end

    def started?
      @started
    end

    def start
      raise @start_error if @start_error

      @started = true
    end

    def finish
      @finishes += 1
      @started = false
    end

    def request(_request, body)
      raise @request_error if @request_error

      sleep @delay if @delay.positive?
      @bodies << body
      response = Net::HTTPResponse.new('1.1', @status.to_s, 'Test response')
      response.instance_variable_set(:@read, true)
      response.body = @body
      response
    end
  end

  # A persistent HTTP/1.1 server, with an independent handler per connection.
  class LoopbackServer
    attr_reader :port

    def initialize(statuses: [204], body: '', delay: 0)
      @listener = TCPServer.new('127.0.0.1', 0)
      @port = @listener.addr[1]
      @mutex = Mutex.new
      @requests = []
      @sockets = []
      @handlers = []
      @errors = []
      @acceptor = Thread.new do
        loop do
          socket = @listener.accept
          @sockets << socket
          @handlers << Thread.new(socket) do |connection|
            begin
              while connection.gets
                headers = {}
                while (line = connection.gets) && line != "\r\n"
                  key, value = line.split(':', 2)
                  headers[key.downcase] = value.strip
                end
                request_body = connection.read(Integer(headers.fetch('content-length')))
                index = @mutex.synchronize do
                  @requests << request_body
                  @requests.length - 1
                end
                sleep delay if delay.positive?
                status = statuses[index % statuses.length]
                response_body = status == 204 ? '' : body
                connection.write("HTTP/1.1 #{status} Test response\r\n" \
                                 "Content-Length: #{response_body.bytesize}\r\n\r\n#{response_body}")
              end
            rescue StandardError => error
              @mutex.synchronize { @errors << error }
            ensure
              connection.close
            end
          end
        end
      end
    end

    def bodies
      @mutex.synchronize { @requests.dup }
    end

    def close
      @acceptor.kill
      @acceptor.join
      @listener.close
      @sockets.each { |socket| socket.close unless socket.closed? }
      @handlers.each do |thread|
        thread.kill if thread.alive?
        thread.join
      end
    end

    def errors
      @mutex.synchronize { @errors.dup }
    end
  end

  def setup
    Fluent::Test.setup
  end

  def create_driver(extra = '', port: 1, url: nil)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::DynatraceRadiantOutput).configure(%(
      active_gate_url #{url || "http://127.0.0.1:#{port}/api/v2/logs/ingest"}
      api_token #{TOKEN}
      #{extra}
    ))
  end

  def records(count, message: 'message')
    count.times.map { |i| [Fluent::EventTime.new(123, 456_000_000), { 'id' => i, 'message' => message }] }
  end

  def fake_driver(extra = '', agent: FakeAgent.new)
    driver = create_driver(extra)
    driver.instance.define_singleton_method(:create_http_agent) { agent }
    [driver, agent]
  end

  def with_server(**options)
    server = LoopbackServer.new(**options)
    yield server
    assert_empty server.errors
  ensure
    server&.close
  end

  def assert_records_once(bodies, count)
    parsed = bodies.map { |body| JSON.parse(body) }
    assert_true parsed.all? { |batch| batch.is_a?(Array) && !batch.empty? }
    assert_equal((0...count).to_a, parsed.flatten.map { |record| record.fetch('id') }.sort)
    assert_true bodies.all? { |body| body.end_with?("\n") }
  end

  def test_default_and_explicit_buffer_settings
    driver = create_driver
    buffer = driver.instance.buffer_config
    assert_equal 64 * 1024 * 1024, driver.instance.buffer.total_limit_size
    assert_equal :drop_oldest_chunk, buffer.overflow_action
    assert_equal 5 * 1024 * 1024, buffer.chunk_limit_size
    assert_equal 5, buffer.flush_interval
    assert_true buffer.flush_at_shutdown
    assert_equal 4 * 1024 * 1024, driver.instance.max_request_bytes
    assert_true driver.instance.inject_timestamp

    explicit = create_driver(%(
      <buffer>
        overflow_action block
        total_limit_size 16m
      </buffer>
    )).instance
    assert_equal :block, explicit.buffer_config.overflow_action
    assert_equal 16 * 1024 * 1024, explicit.buffer.total_limit_size
  end

  def test_rejects_nonpositive_byte_limit
    %w[0 -1].each do |limit|
      assert_raise(Fluent::ConfigError) { create_driver("max_request_bytes #{limit}") }
    end
  end

  def test_timestamp_default_and_disabled
    driver, agent = fake_driver
    driver.instance.write(records(1))
    timestamp = JSON.parse(agent.bodies.first).first.fetch('@timestamp')
    assert_instance_of Integer, timestamp
    assert_equal 123_456, timestamp

    driver, agent = fake_driver('inject_timestamp false')
    driver.instance.write(records(1))
    assert_false JSON.parse(agent.bodies.first).first.key?('@timestamp')
  end

  def test_exact_byte_boundary_includes_delimiters_newline_and_utf8
    record = { 'message' => '©' }
    part = JSON.generate(record)
    limit = 3 + 2 * part.bytesize + 1
    [limit, limit - 1].each do |bytes|
      driver, agent = fake_driver("max_request_bytes #{bytes}\ninject_timestamp false")
      driver.instance.write(2.times.map { [123, record.dup] })
      assert_equal(bytes == limit ? [2] : [1, 1], agent.bodies.map { |body| JSON.parse(body).length })
      assert_true agent.bodies.all? { |body| body.bytesize <= bytes }
    end
  end

  def test_empty_chunk_sends_nothing
    driver, agent = fake_driver
    driver.instance.write([])
    assert_empty agent.bodies
  end

  def test_each_prepared_record_is_serialized_once
    calls = 0
    message = Object.new
    message.define_singleton_method(:to_json) do |*_args|
      calls += 1
      '"message"'
    end
    driver, agent = fake_driver("batch_size 2\nmax_request_bytes 150")
    driver.instance.write(records(7, message: message))
    assert_equal 7, calls
    assert_records_once(agent.bodies, 7)
  end

  def test_record_and_byte_limits_apply_together
    driver, agent = fake_driver("batch_size 3\nmax_request_bytes 2k")
    driver.instance.write(records(50, message: '©' * 200))
    assert_operator agent.bodies.length, :>, 1
    assert_true agent.bodies.all? { |body| body.bytesize <= 2048 && JSON.parse(body).length <= 3 }
    assert_records_once(agent.bodies, 50)
  end

  def test_oversized_single_record_is_alone_and_warns_without_content_or_token
    driver, agent = fake_driver('max_request_bytes 100')
    chunk = records(3)
    chunk[1][1].merge!('message' => 'private-content' * 100, 'log_type' => "access-#{TOKEN}")
    driver.instance.write(chunk)
    assert_equal [1, 1, 1], agent.bodies.map { |body| JSON.parse(body).length }
    assert_operator agent.bodies[1].bytesize, :>, 100
    assert_records_once(agent.bodies, 3)
    logs = driver.logs.join
    assert_include logs, 'warn'
    assert_include logs, 'request_bytes='
    assert_include logs, 'access-[REDACTED]'
    assert_not_include logs, 'private-content'
    assert_not_include logs, TOKEN
  end

  data('400' => 400, '413' => 413)
  def test_permanent_failure_drops_batch_and_continues(status)
    driver, agent = fake_driver('batch_size 2', agent: FakeAgent.new(status, "rejected #{TOKEN}"))
    assert_nothing_raised { driver.instance.write(records(5)) }
    assert_equal [2, 2, 1], agent.bodies.map { |body| JSON.parse(body).length }
    logs = driver.logs.join
    assert_include logs, 'error'
    assert_include logs, "status=#{status}"
    assert_include logs, 'record_count=2'
    assert_include logs, 'rejected [REDACTED]'
    assert_not_include logs, TOKEN
  end

  data('401' => 401, '403' => 403, '404' => 404, '408' => 408, '429' => 429,
       '500' => 500, '503' => 503, '302' => 302)
  def test_retryable_response_raises_without_echoing_response_or_token(status)
    driver, agent = fake_driver('batch_size 2', agent: FakeAgent.new(status, "failure #{TOKEN}"))
    error = assert_raise(RuntimeError) { driver.instance.write(records(5)) }
    assert_equal "Dynatrace API error: #{status}", error.message
    assert_equal 1, agent.bodies.length
    assert_not_include driver.logs.join, TOKEN
  end

  def test_200_warns_with_redacted_bounded_body
    driver, = fake_driver('', agent: FakeAgent.new(200, "partial #{TOKEN} #{'©' * 600}TAIL"))
    assert_nothing_raised { driver.instance.write(records(1)) }
    logs = driver.logs.join
    assert_include logs, 'warn'
    assert_include logs, 'status=200'
    assert_include logs, 'partial [REDACTED]'
    assert_include logs, '©' * 493
    assert_not_include logs, '©' * 494
    assert_not_include logs, 'TAIL'
    assert_not_include logs, TOKEN
  end

  data('201' => 201, '202' => 202, '204' => 204, '299' => 299)
  def test_other_2xx_responses_succeed_without_warning(status)
    driver, = fake_driver('', agent: FakeAgent.new(status))
    assert_nothing_raised { driver.instance.write(records(1)) }
    assert_not_include driver.logs.join, 'warn'
    assert_not_include driver.logs.join, 'error'
  end

  data('read timeout' => Net::ReadTimeout, 'write timeout' => Net::WriteTimeout, 'network' => IOError)
  def test_transport_errors_still_raise_and_redact_token(error_class)
    driver, agent = fake_driver
    agent.request_error = error_class.new("transport #{TOKEN}")
    error = assert_raise(error_class) { driver.instance.write(records(1)) }
    assert_not_include error.full_message, TOKEN
    assert_nil error.cause
    assert_not_include driver.logs.join, TOKEN
  end

  def test_transport_error_without_token_keeps_original_exception
    driver, agent = fake_driver
    agent.request_error = Net::ReadTimeout.new
    error = assert_raise(Net::ReadTimeout) { driver.instance.write(records(1)) }
    assert_same agent.request_error, error
  end

  def test_retrying_chunk_can_send_earlier_batches_twice
    driver, agent = fake_driver('batch_size 2')
    statuses = [204, 500, 204, 204]
    original_request = agent.method(:request)
    agent.define_singleton_method(:request) do |request, body|
      @status = statuses.shift
      original_request.call(request, body)
    end
    chunk = records(4)
    assert_raise(RuntimeError) { driver.instance.write(chunk) }
    assert_nothing_raised { driver.instance.write(chunk) }
    assert_equal [[0, 1], [2, 3], [0, 1], [2, 3]],
                 agent.bodies.map { |body| JSON.parse(body).map { |record| record['id'] } }
  end

  def test_ioerror_on_start_replaces_only_current_threads_agent
    driver = create_driver
    broken = FakeAgent.new
    broken.start_error = IOError.new('closed')
    replacement = FakeAgent.new
    other = FakeAgent.new
    plugin = driver.instance
    agents = [broken, replacement, other]
    plugin.define_singleton_method(:create_http_agent) { agents.shift }
    plugin.write(records(1))
    Thread.new { plugin.write(records(1)) }.value
    plugin.write(records(1))
    assert_equal 2, replacement.bodies.length
    assert_equal 1, other.bodies.length
    assert_empty broken.bodies
    assert_equal 2, plugin.instance_variable_get(:@agents).length
  end

  def test_agents_are_lazy_per_thread_and_all_finished_after_shutdown
    driver = create_driver
    agents = []
    driver.instance.define_singleton_method(:create_http_agent) do
      agent = FakeAgent.new
      agents << agent
      agent
    end
    driver.run do
      assert_empty agents
      threads = 2.times.map { Thread.new { 2.times { driver.instance.write(records(1)) } } }
      threads.each(&:value)
      assert_equal [2, 2], agents.map { |agent| agent.bodies.length }
    end
    assert_equal [1, 1], agents.map(&:finishes)
    assert_empty driver.instance.instance_variable_get(:@agents)
  end

  def test_two_flush_threads_use_separate_agents_for_multiple_buffered_chunks
    driver = create_driver(%(
      batch_size 3
      max_request_bytes 2k
      <buffer>
        flush_thread_count 2
        chunk_limit_size 2k
        total_limit_size 16m
        overflow_action block
        flush_thread_interval 0.01
        flush_thread_burst_interval 0.01
      </buffer>
    ))
    agents = []
    driver.instance.define_singleton_method(:create_http_agent) do
      agent = FakeAgent.new(delay: 0.02)
      agents << agent
      agent
    end
    driver.run(default_tag: 'test.logs') { driver.feed(records(100, message: 'concurrent' * 20)) }
    assert_equal 2, agents.length
    assert_true agents.all? { |agent| agent.bodies.length > 1 }
    assert_records_once(agents.flat_map(&:bodies), 100)
    assert_equal [1, 1], agents.map(&:finishes)
    assert_empty driver.instance.instance_variable_get(:@agents)
    assert_not_include driver.logs.join, 'error'
  end

  data('EC' => :ec, 'RSA' => :rsa)
  def test_client_key_accepts_ec_and_rsa(kind)
    key = kind == :ec ? OpenSSL::PKey::EC.generate('prime256v1') : OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
    cert.public_key = key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest::SHA256.new)
    Tempfile.create(['dynatrace-client', '.pem']) do |cert_file|
      Tempfile.create(['dynatrace-client-key', '.pem']) do |key_file|
        cert_file.write(cert.to_pem)
        cert_file.flush
        key_file.write(key.to_pem)
        key_file.flush
        driver = create_driver("client_cert #{cert_file.path}\nclient_key #{key_file.path}",
                               url: 'https://127.0.0.1/api/v2/logs/ingest')
        agent = driver.instance.send(:create_http_agent)
        assert_instance_of key.class, agent.key
        assert_true agent.cert.check_private_key(agent.key)
        assert_false agent.started?
      end
    end
  end

  def test_loopback_byte_limited_batches_and_oversized_record
    with_server do |server|
      driver = create_driver('max_request_bytes 2k', port: server.port)
      chunk = records(50, message: '©' * 100)
      chunk[25][1]['message'] = 'large' * 1000
      driver.run do
        driver.instance.write(chunk)
      end
      bodies = server.bodies
      assert_operator bodies.length, :>, 1
      assert_records_once(bodies, 50)
      oversized = bodies.select { |body| body.bytesize > 2048 }
      assert_equal 1, oversized.length
      assert_equal [25], JSON.parse(oversized.first).map { |record| record['id'] }
      assert_include driver.logs.join, 'exceeds max_request_bytes'
    end
  end

  data('400' => 400, '413' => 413)
  def test_loopback_permanent_failure_continues_with_later_batches(status)
    with_server(statuses: [status, 204], body: "rejected #{TOKEN}") do |server|
      driver = create_driver('batch_size 2', port: server.port)
      driver.run do
        assert_nothing_raised { driver.instance.write(records(4)) }
      end
      assert_records_once(server.bodies, 4)
      assert_include driver.logs.join, "status=#{status}"
      assert_include driver.logs.join, 'error'
      assert_not_include driver.logs.join, TOKEN
    end
  end

  data('429' => 429, '500' => 500, '401' => 401)
  def test_loopback_retryable_failure_raises(status)
    with_server(statuses: [status], body: "failure #{TOKEN}") do |server|
      driver = create_driver('batch_size 2', port: server.port)
      driver.run do
        error = assert_raise(RuntimeError) { driver.instance.write(records(4)) }
        assert_not_include error.full_message, TOKEN
      end
      assert_equal 1, server.bodies.length
      assert_not_include driver.logs.join, TOKEN
    end
  end

  def test_loopback_200_partial_success_warns
    with_server(statuses: [200], body: "some rejected #{TOKEN}") do |server|
      driver = create_driver('', port: server.port)
      driver.run { assert_nothing_raised { driver.instance.write(records(1)) } }
      assert_include driver.logs.join, 'warn'
      assert_include driver.logs.join, 'some rejected [REDACTED]'
      assert_not_include driver.logs.join, TOKEN
    end
  end

  def test_loopback_two_flush_threads_send_several_chunks_without_duplicates
    with_server(delay: 0.02) do |server|
      driver = create_driver(%(
        batch_size 3
        max_request_bytes 2k
        <buffer>
          flush_thread_count 2
          chunk_limit_size 2k
          total_limit_size 16m
          overflow_action block
          flush_thread_interval 0.01
          flush_thread_burst_interval 0.01
        </buffer>
      ), port: server.port)
      Timeout.timeout(20) do
        driver.run(default_tag: 'test.logs') { driver.feed(records(100, message: 'concurrent' * 20)) }
      end
      assert_records_once(server.bodies, 100)
      assert_operator server.bodies.length, :>, 10
      assert_not_include driver.logs.join, 'error'
      assert_not_include driver.logs.join, TOKEN
      assert_empty driver.instance.instance_variable_get(:@agents)
    end
  end
end
