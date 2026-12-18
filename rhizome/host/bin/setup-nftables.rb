#!/bin/env ruby
# frozen_string_literal: true

require_relative "../lib/nftables_setup"

NftablesSetup.new(ARGV).run
