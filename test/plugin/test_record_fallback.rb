# frozen_string_literal: true

require 'test/unit'
require 'fluent/test'
require 'fluent/test/driver/output'
require 'fluent/plugin/out_dynatrace_radiant'
require 'socket'
require 'timeout'

class DynatraceRadiantRecordFallbackTest < Test::Unit::TestCase
  ERROR_LINE = '2026-10-14T17:29:48,246 ERROR com.rli.slapd.server.SSLHelper:83 - Error when loading the default SSL context from ZK: ...'
  INFO_LINE = '2026-10-14T17:29:48,320 INFO  com.rli.security.FIPSManager:395 - Converting KeyStore ...'

  def setup
    Fluent::Test.setup
  end

  def create_driver(extra = '', port: 1)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::DynatraceRadiantOutput).configure(%(
      active_gate_url http://127.0.0.1:#{port}/api/v2/logs/ingest
      api_token test-token
      #{extra}
    ))
  end

  def write_records(records, extra = '')
    plugin = create_driver(extra).instance
    sent = []
    plugin.define_singleton_method(:send_batch) { |batch| sent.concat(batch) }
    plugin.write(records.map { |record| [123, record] })
    sent
  end

  def access_record
    {
      'LOGID' => 42, 'LOGDATE' => '2026-10-14', 'LOGTIME' => '17:29:48',
      'LOGTYPE' => 1, 'SERVERID' => 'fid-0', 'SERVERPORT' => 2389,
      'SESSIONID' => 7, 'MSGID' => 2, 'CLIENTIP' => '127.0.0.1',
      'BINDDN' => 'cn=Jane Doe,dc=example', 'BINDUSER' => '',
      'CONNNB' => '', 'OPNB' => '', 'OPCODE' => '', 'OPNAME' => 'SEARCH',
      'BASEDN' => 'dc=example', 'ATTRIBUTES' => '', 'SCOPE' => 'SUB',
      'FILTER' => '(uid=jdoe)', 'SIZELIMIT' => '', 'TIMELIMIT' => '',
      'LDAPCONTROLS' => '', 'CHANGES' => '', 'RESULTCODE' => 0,
      'ERRORMESSAGE' => '', 'MATCHEDDN' => '', 'NBENTRIES' => 3, 'ETIME' => '0.02',
      'hostname' => 'fid-0', 'clustername' => 'test', 'log_type' => 'vds_server_access'
    }
  end

  def test_defaults_and_version
    plugin = create_driver.instance
    assert_equal :logfmt, plugin.content_fallback
    assert_equal [], plugin.content_fallback_exclude_keys
    assert_equal true, plugin.level_from_message
    assert_equal 'RESULTCODE', plugin.ldap_result_code_key
    assert_equal '0.1.2', Fluent::Plugin::DynatraceRadiantConstants::VERSION
  end

  def test_rejects_invalid_fallback_mode
    assert_raise(Fluent::ConfigError) { create_driver('content_fallback yaml') }
  end

  def test_access_log_logfmt_preserves_order_and_original_fields
    original = access_record
    output = write_records([original.dup]).first
    assert_equal 'LOGID=42 LOGDATE=2026-10-14 LOGTIME=17:29:48 LOGTYPE=1 SERVERID=fid-0 ' \
                 'SERVERPORT=2389 SESSIONID=7 MSGID=2 CLIENTIP=127.0.0.1 ' \
                 'BINDDN="cn=Jane Doe,dc=example" OPNAME=SEARCH BASEDN="dc=example" ' \
                 'SCOPE=SUB FILTER="(uid=jdoe)" RESULTCODE=0 NBENTRIES=3 ETIME=0.02 ' \
                 'hostname=fid-0 clustername=test log_type=vds_server_access', output['content']
    assert_equal 'INFO', output['loglevel']
    original.each { |key, value| assert_equal value, output[key] }
    assert_not_match(/loglevel=/, output['content'])
  end

  def test_json_mode_keeps_types_and_skips_empty_nil_and_timestamp
    output = write_records([access_record.merge('nil' => nil, '@timestamp' => 99)], 'content_fallback json').first
    fields = JSON.parse(output['content'])
    assert_equal access_record.reject { |_, value| value == '' }, fields
    assert_equal 42, fields['LOGID']
    assert_equal 'INFO', output['loglevel']
    assert_false fields.key?('loglevel')
    assert_false fields.key?('@timestamp')
  end

  def test_none_mode_still_derives_level
    output = write_records([access_record], 'content_fallback none').first
    assert_false output.key?('content')
    assert_equal 'INFO', output['loglevel']
  end

  data(%w[content message payload body log _raw Content BODY].to_h { |key| [key, key] })
  def test_existing_content_keys_are_preserved(key)
    record = { key => INFO_LINE }
    output = write_records([record.dup]).first
    assert_equal INFO_LINE, output[key]
    assert_equal 'INFO', output['loglevel']
    assert_equal record.merge('@timestamp' => 123_000), output.reject { |name, _| name == 'loglevel' }
  end

  def test_content_priority_is_independent_of_record_order
    output = write_records([{ 'message' => ERROR_LINE, 'CONTENT' => INFO_LINE }]).first
    assert_equal 'INFO', output['loglevel']
  end

  def test_nil_keys_are_absent_but_empty_content_is_present
    output = write_records([{ 'content' => nil, 'Level' => nil, 'RESULTCODE' => 0 }]).first
    assert_equal 'RESULTCODE=0', output['content']
    assert_equal 'INFO', output['loglevel']
    output = write_records([{ 'content' => '', 'message' => ERROR_LINE }]).first
    assert_equal '', output['content']
    assert_false output.key?('loglevel')
  end

  def test_exclusions_are_exact_and_do_not_remove_original_fields
    output = write_records([{ 'secret' => 'hidden', 'Secret' => 'visible', 'empty' => '', 'nil' => nil }],
                           'content_fallback_exclude_keys ["secret"]').first
    assert_equal 'Secret=visible', output['content']
    assert_equal 'hidden', output['secret']
  end

  def test_timestamp_is_omitted_before_and_after_injection
    [false, true].each do |inject|
      output = write_records([{ 'id' => 1, '@timestamp' => 99 }], "inject_timestamp #{inject}").first
      assert_equal 'id=1', output['content']
      assert_equal(inject ? 123_000 : 99, output['@timestamp'])
    end
  end

  def test_empty_fallback_does_not_add_content
    [:logfmt, :json].each do |mode|
      output = write_records([{ 'empty' => '', 'nil' => nil, '@timestamp' => 1 }], "content_fallback #{mode}").first
      assert_false output.key?('content')
    end
  end

  def test_logfmt_escaping_and_controls
    output = write_records([{ 'value' => "a\\b\"c\nd\re\tf=1", 'space' => ' ', 'control' => "\u0001" }]).first
    assert_equal "value=\"a\\\\b\\\"c\\nd\\re\\tf=1\" space=\" \" control=\"\u0001\"", output['content']
    assert_nothing_raised { JSON.generate(output) }
  end

  data('ERROR example' => [ERROR_LINE, 'ERROR'], 'INFO double space' => [INFO_LINE, 'INFO'],
       'WARNING' => ['2026-10-14T17:29:48 WARNING warning', 'WARN'],
       'thread token' => ['[2026-10-14T17:29:48.123Z] [main] DEBUG detail', 'DEBUG'],
       'short date and time' => ['2026-1-2 7:08 NOTICE detail', 'NOTICE'],
       'zone colon' => ['2026-10-14T17:29:48+05:30 CRITICAL detail', 'CRITICAL'],
       'zone no colon' => ['2026-10-14T17:29:48-0500 SEVERE detail', 'SEVERE'],
       'multiline' => ["#{ERROR_LINE}\n\tat example.Main.run(Main.java:1)", 'ERROR'],
       'later level' => ['2026-10-14T17:29:48 logger ERROR detail', nil],
       'lowercase' => ['2026-10-14T17:29:48 error detail', nil],
       'no timestamp' => ['ERROR detail', nil],
       'later timestamp' => ['prefix 2026-10-14T17:29:48 ERROR detail', nil],
       'later line' => ["banner\n2026-10-14T17:29:48 ERROR detail", nil],
       'word boundary' => ['2026-10-14T17:29:48 ERRORS detail', nil],
       'two thread tokens' => ['2026-10-14T17:29:48 [main] [worker] ERROR detail', nil],
       'oversized thread' => ["2026-10-14T17:29:48 [#{'a' * 129}] ERROR detail", nil],
       'beyond byte limit' => ["2026-10-14T17:29:48 #{' ' * 240}ERROR detail", nil])
  def test_text_level_parsing(example)
    line, expected = example
    output = write_records([{ 'message' => line }]).first
    assert_equal expected, output['loglevel']
    assert_equal line, output['message']
  end

  def test_all_supported_text_levels
    %w[TRACE DEBUG INFO NOTICE WARN WARNING ERROR SEVERE FATAL CRITICAL].each do |level|
      output = write_records([{ 'message' => "2026-10-14T17:29:48 #{level} detail" }]).first
      assert_equal(level == 'WARNING' ? 'WARN' : level, output['loglevel'])
    end
  end

  data(%w[loglevel STATUS severity Level syslog.severity log_level log.level @l SeverityText lvl levelname].to_h { |key| [key, key] })
  def test_existing_levels_are_untouched(key)
    record = { 'message' => ERROR_LINE, key => 'custom', 'RESULTCODE' => 0 }
    assert_equal record.merge('@timestamp' => 123_000), write_records([record.dup]).first
  end

  def test_empty_and_false_levels_are_present
    ['', false].each do |value|
      record = { 'message' => ERROR_LINE, 'Level' => value }
      assert_equal record.merge('@timestamp' => 123_000), write_records([record.dup]).first
    end
  end

  data('integer zero' => [0, 'INFO'], 'string zero' => ['0', 'INFO'],
       '32' => [32, 'WARN'], '49' => [49, 'WARN'], '51' => [51, 'ERROR'],
       'padded 80' => [' 80 ', 'ERROR'], 'empty' => ['', nil], 'letters' => ['abc', nil],
       'nil' => [nil, nil], 'float' => [0.0, nil], 'negative string' => ['-1', nil],
       'float string' => ['0.0', nil])
  def test_ldap_mapping(example)
    value, expected = example
    output = write_records([{ 'RESULTCODE' => value }]).first
    assert_equal expected, output['loglevel']
  end

  def test_all_named_ldap_codes_and_other_integers
    { 'INFO' => [0, 5, 6, 10, 14], 'ERROR' => [1, 51, 52, 53, 54, 80], 'WARN' => [-1, 32, 49, 999] }.each do |level, codes|
      codes.each { |code| assert_equal level, write_records([{ 'RESULTCODE' => code }]).first['loglevel'] }
    end
  end

  def test_text_takes_priority_over_ldap_and_unmatched_text_falls_back
    outputs = write_records([{ 'message' => ERROR_LINE, 'RESULTCODE' => 0 },
                             { 'message' => 'plain message', 'RESULTCODE' => 51 }])
    assert_equal %w[ERROR ERROR], outputs.map { |record| record['loglevel'] }
  end

  def test_disabled_text_derivation_still_allows_ldap
    outputs = write_records([{ 'message' => ERROR_LINE }, { 'message' => ERROR_LINE, 'RESULTCODE' => 0 }],
                            'level_from_message false')
    assert_false outputs.first.key?('loglevel')
    assert_equal 'INFO', outputs.last['loglevel']
  end

  def test_disabled_and_custom_ldap_key
    output = write_records([{ 'RESULTCODE' => 51 }], 'ldap_result_code_key ""').first
    assert_false output.key?('loglevel')
    output = write_records([{ 'result' => '51', 'RESULTCODE' => 0 }], 'ldap_result_code_key result').first
    assert_equal 'ERROR', output['loglevel']
  end

  def test_binary_utf8_and_invalid_bytes_in_all_fallback_modes
    %w[logfmt json none].each do |mode|
      output = write_records([{ "key\xC2\xA9".b => "Copyright \xC2\xA9\xFF".b }], "content_fallback #{mode}").first
      assert_equal "Copyright ©\uFFFD", output['key©']
      assert_nothing_raised { JSON.generate(output) }
      assert_include output['content'], '©' unless mode == 'none'
      assert_include output['content'], "\uFFFD" unless mode == 'none'
    end
  end

  def test_existing_binary_message_and_level_are_sanitized
    output = write_records([{ 'message' => "#{ERROR_LINE} Copyright \xC2\xA9\xFF".b, 'Level' => 'INFO'.b }]).first
    assert_equal "#{ERROR_LINE} Copyright ©\uFFFD", output['message']
    assert_equal 'INFO', output['Level']
    assert_false output.key?('content')
    assert_false output.key?('loglevel')
  end

  def test_invalid_utf8_and_other_encodings
    output = write_records([{ 'message' => "#{ERROR_LINE}\xFF", 'latin' => "caf\xE9".dup.force_encoding('ISO-8859-1'),
                              'wide' => '©'.encode('UTF-16LE') }]).first
    assert_equal "#{ERROR_LINE}\uFFFD", output['message']
    assert_equal 'café', output['latin']
    assert_equal '©', output['wide']
    assert_equal 'ERROR', output['loglevel']
  end

  def test_text_prefix_cut_in_middle_of_utf8_character
    prefix = '2026-10-14T17:29:48 INFO '
    line = "#{prefix}#{'a' * (255 - prefix.bytesize)}©".b
    assert_equal 'INFO', write_records([{ 'message' => line }]).first['loglevel']
  end

  def test_logfmt_quotes_unicode_whitespace_and_keeps_false_and_zero
    output = write_records([{ 'space' => "a\u00A0b", 'false' => false, 'zero' => 0 }]).first
    assert_equal "space=\"a\u00A0b\" false=false zero=0", output['content']
  end

  def test_nested_values_are_json_encoded_and_sanitized
    nested = { "key\xC2\xA9".b => ["\xFF".b, { 'value' => "\xC2\xA9".b }, 2, nil] }
    expected = { 'key©' => ["\uFFFD", { 'value' => '©' }, 2, nil] }
    %w[logfmt json].each do |mode|
      output = write_records([{ 'nested' => nested, 'array' => ["\xC2\xA9".b] }], "content_fallback #{mode}").first
      assert_equal expected, output['nested']
      assert_equal ['©'], output['array']
      if mode == 'json'
        assert_equal({ 'nested' => expected, 'array' => ['©'] }, JSON.parse(output['content']))
      else
        assert_equal 'nested=' + JSON.generate(JSON.generate(expected)) + ' array="[\\"©\\"]"', output['content']
      end
      assert_nothing_raised { JSON.generate(output) }
    end
  end

  def test_batch_size_is_preserved
    plugin = create_driver('batch_size 2').instance
    batches = []
    plugin.define_singleton_method(:send_batch) { |batch| batches << batch }
    plugin.write(3.times.map { |i| [123, { 'id' => i }] })
    assert_equal [2, 1], batches.map(&:size)
    assert_equal %w[id=0 id=1 id=2], batches.flatten.map { |record| record['content'] }
  end

  def test_buffered_output_posts_prepared_records_to_loopback
    server = TCPServer.new('127.0.0.1', 0)
    received = Queue.new
    thread = Thread.new do
      Timeout.timeout(10) do
        socket = server.accept
        begin
          request_line = socket.gets
          headers = {}
          while (line = socket.gets) && line != "\r\n"
            key, value = line.split(':', 2)
            headers[key.downcase] = value.strip
          end
          body = socket.read(Integer(headers.fetch('content-length')))
          received << [request_line, headers, JSON.parse(body)]
          socket.write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        ensure
          socket.close
        end
      end
    end
    driver = create_driver("inject_timestamp true\n<buffer>\nflush_mode immediate\n</buffer>",
                           port: server.addr[1])
    Timeout.timeout(15) do
      driver.run(default_tag: 'test.logs') do
        driver.feed([[123, access_record], [123, { 'message' => "#{ERROR_LINE} Copyright \xC2\xA9\xFF".b }]])
      end
      thread.value
      request_line, headers, records = received.pop
      assert_equal "POST /api/v2/logs/ingest HTTP/1.1\r\n", request_line
      assert_equal 'Api-Token test-token', headers['authorization']
      assert_equal 'application/json; charset=utf-8', headers['content-type']
      assert_equal 'fluent-plugin-dynatrace-radiant/0.1.2', headers['user-agent']
      assert_equal 2, records.size
      assert_equal 'INFO', records[0]['loglevel']
      assert_include records[0]['content'], 'BINDDN="cn=Jane Doe,dc=example"'
      assert_not_include records[0]['content'], 'loglevel='
      assert_not_include records[0]['content'], '@timestamp='
      assert_equal 'ERROR', records[1]['loglevel']
      assert_equal "#{ERROR_LINE} Copyright ©\uFFFD", records[1]['message']
      assert_false records[1].key?('content')
      assert_equal [123_000, 123_000], records.map { |record| record['@timestamp'] }
    end
  ensure
    server&.close
    thread&.kill if thread&.alive?
    thread&.join
  end

  def test_buffered_output_prepares_deserialized_binary_records
    driver = create_driver('inject_timestamp true')
    sent = []
    driver.instance.define_singleton_method(:send_batch) { |batch| sent.concat(JSON.parse(JSON.generate(batch))) }
    driver.run(default_tag: 'test.logs') do
      driver.feed([[123, access_record], [123, { 'message' => "#{ERROR_LINE} Copyright \xC2\xA9\xFF".b }]])
    end
    assert_equal 2, sent.size
    assert_equal %w[INFO ERROR], sent.map { |record| record['loglevel'] }
    assert_equal [123_000, 123_000], sent.map { |record| record['@timestamp'] }
    assert_include sent[0]['content'], 'FILTER="(uid=jdoe)"'
    assert_not_include sent[0]['content'], 'loglevel='
    assert_not_include sent[0]['content'], '@timestamp='
    assert_equal "#{ERROR_LINE} Copyright ©\uFFFD", sent[1]['message']
  end
end
