# frozen_string_literal: true

require_relative 'lib/fluent/plugin/dynatrace_radiant_constants'

Gem::Specification.new do |gem|
  gem.name = 'fluent-plugin-dynatrace-radiant'
  gem.version = Fluent::Plugin::DynatraceRadiantConstants::VERSION
  gem.authors = ['Radiant Logic, Inc.']
  gem.email = ['support@radiantlogic.com']
  gem.summary = 'Modernized Fluentd output plugin for Dynatrace log ingest API v2'
  gem.description = 'A production-hardened fork of fluent-plugin-dynatrace with multi-worker support, ' \
                    'configurable timeouts, TLS certificate options, and batch size limits. ' \
                    'Ruby 3.0+ optimized.'
  gem.homepage = 'https://github.com/gnanirahulnutakki/fluent-plugin-dynatrace-radiant'
  gem.licenses = ['Apache-2.0']

  gem.metadata = {
    'bug_tracker_uri' => 'https://github.com/gnanirahulnutakki/fluent-plugin-dynatrace-radiant/issues',
    'source_code_uri' => 'https://github.com/gnanirahulnutakki/fluent-plugin-dynatrace-radiant',
    'rubygems_mfa_required' => 'true'
  }

  gem.files = Dir['lib/**/*.rb', 'LICENSE']
  gem.require_paths = ['lib']
  gem.required_ruby_version = '>= 3.0.0'

  gem.add_runtime_dependency 'fluentd', ['>= 1.0', '< 2']
  gem.add_development_dependency 'bundler', ['>= 2', '< 3']
  gem.add_development_dependency 'rake', '~> 13.0'
  gem.add_development_dependency 'test-unit', '~> 3.6'
end
