# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true
require "bundler/setup"
require_relative "lib/zero_x_da/trading_lab/http_app"
# A configured store must be usable before traffic is served: migrations are idempotent and
# serialized by an advisory lock, and a database that cannot be reached stops the boot.
store = ZeroXDA::TradingLab::ResearchStore.from_env
store&.migrate!
# Scores the BTC paper windows of the capture mounted beside the service, if any.
quant = store && ZeroXDA::TradingLab::QuantScores.new(store).start
# Makes paper hints for OKX's five-minute BTC contracts from public data. It never orders anything.
hints = store && ZeroXDA::TradingLab::QuantHints.new(store).start
run ZeroXDA::TradingLab::HTTPApp.new(store: store, quant: quant, hints: hints)
