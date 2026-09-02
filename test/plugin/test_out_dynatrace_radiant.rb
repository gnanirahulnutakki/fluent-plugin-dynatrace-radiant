# frozen_string_literal: true

require 'test/unit'
require 'fluent/test'
require 'fluent/test/driver/output'
require 'fluent/plugin/out_dynatrace_radiant'

class DynatraceRadiantOutputTest < Test::Unit::TestCase
  def setup
    Fluent::Test.setup
  end

  def create_driver(conf)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::DynatraceRadiantOutput).configure(conf)
  end

  def test_configure_requires_active_gate_url
    assert_raise(Fluent::ConfigError) do
      create_driver(%(
        api_token test-token
      ))
    end
  end

  def test_configure_requires_api_token
    assert_raise(Fluent::ConfigError) do
      create_driver(%(
        active_gate_url https://example.com/api/logs/ingest
        api_token
      ))
    end
  end

  def test_configure_rejects_invalid_scheme
    assert_raise(Fluent::ConfigError) do
      create_driver(%(
        active_gate_url ftp://example.com/api/logs/ingest
        api_token test-token
      ))
    end
  end

  def test_configure_valid
    d = create_driver(%(
      active_gate_url https://example.com/api/logs/ingest
      api_token test-token
    ))
    assert_equal 'https://example.com/api/logs/ingest', d.instance.active_gate_url
    assert_equal true, d.instance.multi_workers_ready?
    assert_equal 10, d.instance.open_timeout
    assert_equal 30, d.instance.read_timeout
    assert_equal 5000, d.instance.batch_size
  end

  def test_configure_with_tls_options
    d = create_driver(%(
      active_gate_url https://example.com/api/logs/ingest
      api_token test-token
      ssl_verify_none false
      open_timeout 15
      read_timeout 60
      batch_size 1000
    ))
    assert_equal false, d.instance.ssl_verify_none
    assert_equal 15, d.instance.open_timeout
    assert_equal 60, d.instance.read_timeout
    assert_equal 1000, d.instance.batch_size
  end

  def test_registered_under_both_type_names
    %w[dynatrace_radiant dynatrace].each do |type|
      assert_instance_of Fluent::Plugin::DynatraceRadiantOutput, Fluent::Plugin.new_output(type),
                         "@type #{type} should resolve to this plugin"
    end
  end

  def test_vendor_neutral_loader_file_resolves_type
    # Simulates a config that names @type dynatrace before anything has required the
    # radiant file: Fluentd's registry requires fluent/plugin/out_dynatrace, which the
    # gem must ship.
    assert_nothing_raised { require 'fluent/plugin/out_dynatrace' }
    assert_instance_of Fluent::Plugin::DynatraceRadiantOutput, Fluent::Plugin.new_output('dynatrace')
  end
end
