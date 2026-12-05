# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/okx_public"

class OkxPublicTest < Minitest::Test
  Public = ZeroXDA::TradingLab::OkxPublic
  PATH = "/api/v5/market/history-candles"

  def client(answers, log)
    transport = ->(_uri) { answers.shift }
    Public.new(throttle: { lock: Mutex.new, last_request_at: nil }, min_interval: 0, transport: transport,
               clock: -> { 0.0 }, sleeper: ->(_) {}, log: ->(line) { log << line })
  end

  def test_an_http_429_is_logged_with_its_endpoint_and_never_its_query
    log = []
    api = client([[429, ""]], log)
    assert_raises(Public::RateLimited) { api.data(PATH, { "instId" => "BTC-USDT-SWAP", "uniqueCode" => "SECRETTRADERCODE" }) }
    assert_equal ["okx rate_limited path=#{PATH} via=http_429"], log
  end

  def test_okx_code_50011_is_logged_and_each_retry_attempt_counts
    log = []
    refusal = [200, JSON.generate("code" => "50011", "msg" => "Too Many Requests")]
    api = client([refusal, refusal], log)
    assert_raises(Public::RateLimited) { api.data(PATH, { "instId" => "BTC-USDT-SWAP" }, retry_transient: true) }
    assert_equal ["okx rate_limited path=#{PATH} via=okx_code_50011"] * 2, log
  end

  def test_a_success_and_other_errors_log_nothing
    log = []
    api = client([[200, JSON.generate("code" => "0", "data" => [{}])], [200, JSON.generate("code" => "51001", "msg" => "x")]], log)
    assert_equal [{}], api.data(PATH, {})
    assert_raises(Public::UnknownInstrument) { api.data(PATH, {}) }
    assert_empty log
  end
end
