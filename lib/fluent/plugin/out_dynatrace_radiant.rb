# frozen_string_literal: true

# Copyright 2021 Dynatrace LLC (original)
# Copyright 2026 Radiant Logic, Inc. (radiant fork)
#
# Licensed under the Apache License, Version 2.0

require 'fluent/plugin/output'
require 'net/http'
require 'json'
require_relative 'dynatrace_radiant_constants'

module Fluent
  module Plugin
    class DynatraceRadiantOutput < Output
      Fluent::Plugin.register_output('dynatrace_radiant', self)
      # Also answer to the vendor-neutral name, like the other *-radiant forks do,
      # so `@type dynatrace` works without a loader shim in the consuming image.
      # Fluentd resolves `@type dynatrace` by requiring fluent/plugin/out_dynatrace,
      # which this gem ships as a thin loader for this file.
      Fluent::Plugin.register_output('dynatrace', self)

      helpers :compat_parameters

      CONTENT_KEYS = %w[content message payload body log _raw].freeze
      LEVEL_KEYS = %w[loglevel status severity level syslog.severity log_level log.level @l severitytext lvl levelname].freeze
      TEXT_LEVEL_PATTERN = /\A\[?\d{4}-\d{1,2}-\d{1,2}[T ]
        \d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})?\]?\s+
        (?:\[[^\]\r\n]{0,128}\]\s+)?
        (TRACE|DEBUG|INFO|NOTICE|WARN|WARNING|ERROR|SEVERE|FATAL|CRITICAL)\b/x.freeze

      desc 'The full URL of the Dynatrace log ingestion endpoint'
      config_param :active_gate_url, :string

      desc 'The API token for authentication (needs logs.ingest scope)'
      config_param :api_token, :string, secret: true

      desc 'Disable SSL certificate verification'
      config_param :ssl_verify_none, :bool, default: false

      desc 'Path to CA certificate file for TLS verification'
      config_param :ca_file, :string, default: nil

      desc 'Path to client certificate file for mTLS'
      config_param :client_cert, :string, default: nil

      desc 'Path to client key file for mTLS'
      config_param :client_key, :string, default: nil

      desc 'HTTP connection open timeout in seconds'
      config_param :open_timeout, :integer, default: 10

      desc 'HTTP read timeout in seconds'
      config_param :read_timeout, :integer, default: 30

      desc 'Inject timestamp into each log message'
      config_param :inject_timestamp, :bool, default: true

      desc 'Maximum number of records per batch request'
      config_param :batch_size, :integer, default: 5000

      desc 'Maximum serialized bytes per request, except for an oversized single record'
      config_param :max_request_bytes, :size, default: 4 * 1024 * 1024

      desc 'Generate missing log content as logfmt, JSON, or leave it absent'
      config_param :content_fallback, :enum, list: [:logfmt, :json, :none], default: :logfmt

      desc 'Exact key names to omit from generated content; @timestamp is always omitted'
      config_param :content_fallback_exclude_keys, :array, value_type: :string, default: []

      desc 'Derive a missing log level from a timestamped text message'
      config_param :level_from_message, :bool, default: true

      desc 'LDAP result code field used for a missing log level; empty disables it'
      config_param :ldap_result_code_key, :string, default: 'RESULTCODE'

      config_section :buffer do
        config_set_default :flush_at_shutdown, true
        config_set_default :chunk_limit_size, 5 * 1024 * 1024 # 5MB
        config_set_default :flush_interval, 5
        config_set_default :total_limit_size, 64 * 1024 * 1024 # 64MB per output
        config_set_default :overflow_action, :drop_oldest_chunk
      end

      def configure(conf)
        compat_parameters_convert(conf, :inject)
        super

        raise Fluent::ConfigError, 'api_token is empty' if @api_token.empty?
        raise Fluent::ConfigError, 'max_request_bytes must be positive' unless @max_request_bytes.positive?
        @uri = parse_and_validate_uri(@active_gate_url)
        @agents = {}
        @agents_mutex = Mutex.new
      end

      def after_shutdown
        # Output stops and joins flush threads here, after the final flush.
        super
        @agents_mutex.synchronize do
          @agents.each_value do |agent|
            begin
              agent.finish if agent.started?
            rescue IOError
              # The peer may already have closed this connection.
            end
          end
          @agents.clear
        end
      end

      def write(chunk)
        records = []
        parts = []
        bytes = 3 # Opening bracket, closing bracket and newline.
        chunk.each do |time, record|
          prepare_record(record)
          record['@timestamp'] = (time.to_f * 1000).to_i if @inject_timestamp
          record = utf8_value(record)
          part = JSON.generate(record)

          if !parts.empty? && (records.length >= @batch_size || bytes + 1 + part.bytesize > @max_request_bytes)
            send_batch(records) { "[#{parts.join(',')}]\n" }
            records = []
            parts = []
            bytes = 3
          end

          if part.bytesize + 3 > @max_request_bytes
            info = { request_bytes: part.bytesize + 3 }
            info[:log_type] = redact_token(record['log_type'].to_s) if record.key?('log_type')
            log.warn 'Dynatrace record exceeds max_request_bytes; sending alone', **info
          end
          bytes += part.bytesize + (parts.empty? ? 0 : 1)
          records << record
          parts << part
        end
        send_batch(records) { "[#{parts.join(',')}]\n" } unless records.empty?
      end

      def prefer_buffered_processing
        true
      end

      def multi_workers_ready?
        true # Workers are separate processes; each flush thread has its own HTTP agent.
      end

      def formatted_to_msgpack_binary?
        true
      end

      private

      def prepare_record(record)
        present = {}
        record.each do |key, value|
          normalized_key = utf8_string(key.to_s).downcase
          present[normalized_key] = value unless value.nil? || present.key?(normalized_key)
        end
        content_key = CONTENT_KEYS.find { |key| present.key?(key) }
        level_key = LEVEL_KEYS.find { |key| present.key?(key) }

        # Generate from the original fields, before adding a derived log level.
        content = fallback_content(record) if content_key.nil? && @content_fallback != :none
        if level_key.nil?
          level = level_from_text(present[content_key]) if @level_from_message && content_key
          if level.nil? && !@ldap_result_code_key.empty? && record.key?(@ldap_result_code_key)
            level = level_from_ldap_result_code(record[@ldap_result_code_key])
          end
          record['loglevel'] = level if level
        end
        record['content'] = content if content && !content.empty?
      end

      def level_from_text(value)
        text = utf8_string(value.to_s.byteslice(0, 256))
        match = TEXT_LEVEL_PATTERN.match(text)
        return unless match

        match[1] == 'WARNING' ? 'WARN' : match[1]
      end

      def level_from_ldap_result_code(value)
        if value.is_a?(String)
          value = utf8_string(value).strip
          return unless /\A[0-9]+\z/.match?(value)

          value = value.to_i
        end
        return unless value.is_a?(Integer)

        case value
        when 0, 5, 6, 10, 14 then 'INFO'
        when 1, 51, 52, 53, 54, 80 then 'ERROR'
        else 'WARN'
        end
      end

      def fallback_content(record)
        fields = record.reject do |key, value|
          key == '@timestamp' || @content_fallback_exclude_keys.include?(key) || value.nil? || value.to_s.empty?
        end
        return if fields.empty?

        fields = utf8_value(fields)
        return JSON.generate(fields) if @content_fallback == :json

        fields.map do |key, value|
          text = value.is_a?(Hash) || value.is_a?(Array) ? JSON.generate(value) : utf8_string(value.to_s)
          if /[[:space:]"=\\]|[[:cntrl:]]/.match?(text)
            text = '"' + text.gsub(/[\\"\n\r\t]/) do |char|
              { '\\' => '\\\\', '"' => '\\"', "\n" => '\\n', "\r" => '\\r', "\t" => '\\t' }[char]
            end + '"'
          end
          "#{utf8_string(key.to_s)}=#{text}"
        end.join(' ')
      end

      def utf8_string(value)
        if value.encoding == Encoding::BINARY || value.encoding == Encoding::UTF_8
          value.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
        else
          value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD")
        end
      end

      def utf8_value(value)
        case value
        when String then utf8_string(value)
        when Hash
          value.each_with_object({}) do |(key, item), result|
            result[utf8_value(key)] = utf8_value(item)
          end
        when Array then value.map { |item| utf8_value(item) }
        else value
        end
      end

      def create_http_agent
        agent = Net::HTTP.new(@uri.host, @uri.port)
        agent.open_timeout = @open_timeout
        agent.read_timeout = @read_timeout

        if @uri.scheme == 'https'
          agent.use_ssl = true

          if @ssl_verify_none
            agent.verify_mode = OpenSSL::SSL::VERIFY_NONE
          else
            agent.verify_mode = OpenSSL::SSL::VERIFY_PEER
            agent.ca_file = @ca_file if @ca_file
          end

          if @client_cert && @client_key
            agent.cert = OpenSSL::X509::Certificate.new(File.read(@client_cert))
            agent.key = OpenSSL::PKey.read(File.read(@client_key))
          end
        end

        agent
      end

      def send_batch(records)
        agent = ensure_connection

        # write supplies the body from records serialized once for byte accounting.
        body = yield
        req = Net::HTTP::Post.new(@uri)
        req['Content-Type'] = 'application/json; charset=utf-8'
        req['Authorization'] = "Api-Token #{@api_token}"
        req['User-Agent'] = "fluent-plugin-dynatrace-radiant/#{DynatraceRadiantConstants::VERSION}"

        response = agent.request(req, body)

        status = response.code.to_i
        if status == 200
          log.warn 'Dynatrace API partial success', status: status, body: response_excerpt(response)
        elsif status == 400 || status == 413
          log.error 'Dynatrace API rejected batch; dropping', status: status,
                    record_count: records.length, body: response_excerpt(response)
        elsif !(200..299).cover?(status)
          raise "Dynatrace API error: #{status}"
        end
      rescue StandardError => error
        # Transport errors normally contain no token, but never propagate an echo.
        message = redact_token(error.message)
        raise if message == error.message

        sanitized = error.exception(message)
        # Net::ReadTimeout/WriteTimeout append their IO's inspect to message.
        sanitized.define_singleton_method(:message) { message }
        sanitized.define_singleton_method(:to_s) { message }
        raise sanitized, cause: nil
      end

      def redact_token(text)
        utf8_string(text).gsub(@api_token, '[REDACTED]')
      end

      def response_excerpt(response)
        redact_token(response.body.to_s)[0, 512]
      end

      def ensure_connection
        agent = @agents_mutex.synchronize { @agents[Thread.current] ||= create_http_agent }
        agent.start unless agent.started?
        agent
      rescue IOError
        agent = @agents_mutex.synchronize { @agents[Thread.current] = create_http_agent }
        agent.start
        agent
      end

      def parse_and_validate_uri(uri_string)
        raise Fluent::ConfigError, 'active_gate_url is empty' if uri_string.to_s.empty?

        uri = URI.parse(uri_string)
        raise Fluent::ConfigError, 'active_gate_url scheme must be http or https' unless
          %w[http https].include?(uri.scheme)
        raise Fluent::ConfigError, 'active_gate_url must include a host' if uri.host.nil?

        uri
      end
    end
  end
end
