# frozen_string_literal: true

# Copyright 2026 Radiant Logic, Inc.
#
# Licensed under the Apache License, Version 2.0

# Loader for the vendor-neutral plugin name. Fluentd resolves `@type dynatrace`
# by requiring fluent/plugin/out_dynatrace; the implementation lives in
# out_dynatrace_radiant, which registers both names.
require 'fluent/plugin/out_dynatrace_radiant'
