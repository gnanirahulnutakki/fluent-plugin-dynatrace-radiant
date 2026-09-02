# frozen_string_literal: true

# Copyright 2021 Dynatrace LLC (original)
# Copyright 2026 Radiant Logic, Inc. (radiant fork)
#
# Licensed under the Apache License, Version 2.0

require 'fluent/plugin/output'
require 'net/http'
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
      config_param :inject_timestamp, :bool, default: false

      desc 'Maximum number of records per batch request'
      config_param :batch_size, :integer, default: 5000

      config_section :buffer do
        config_set_default :flush_at_shutdown, true
        config_set_default :chunk_limit_size, 5 * 1024 * 1024 # 5MB
        config_set_default :flush_interval, 5
      end

      def configure(conf)
        compat_parameters_convert(conf, :inject)
        super

        raise Fluent::ConfigError, 'api_token is empty' if @api_token.empty?
        @uri = parse_and_validate_uri(@active_gate_url)
      end

      def start
        super
        @agent = create_http_agent
      end

      def shutdown
        @agent&.finish if @agent&.started?
        super
      end

      def write(chunk)
        records = []
        chunk.each do |time, record|
          record['@timestamp'] = (time.to_f * 1000).to_i if @inject_timestamp
          records.push(record)

          if records.length >= @batch_size
            send_batch(records)
            records = []
          end
        end
        send_batch(records) unless records.empty?
      end

      def prefer_buffered_processing
        true
      end

      def multi_workers_ready?
        true # Thread-safe: each worker gets its own HTTP agent via start()
      end

      def formatted_to_msgpack_binary?
        true
      end

      private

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
            agent.key = OpenSSL::PKey::RSA.new(File.read(@client_key))
          end
        end

        agent
      end

      def send_batch(records)
        ensure_connection

        body = "#{records.to_json}\n"
        req = Net::HTTP::Post.new(@uri)
        req['Content-Type'] = 'application/json; charset=utf-8'
        req['Authorization'] = "Api-Token #{@api_token}"
        req['User-Agent'] = "fluent-plugin-dynatrace-radiant/#{DynatraceRadiantConstants::VERSION}"

        response = @agent.request(req, body)

        unless response.is_a?(Net::HTTPSuccess)
          raise "Dynatrace API error: #{response.code} #{response.message} #{response.body}"
        end
      end

      def ensure_connection
        @agent.start unless @agent.started?
      rescue IOError
        @agent = create_http_agent
        @agent.start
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
