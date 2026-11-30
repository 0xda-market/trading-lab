# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/okx_quotes"
require_relative "../lib/zero_x_da/trading_lab/http_app"

class OkxQuotesTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  T0 = Time.utc(2026, 11, 30, 12, 0, 0)

  def ticker(inst, last: "61000.5", bid: "61000.4", ask: "61000.6", at: T0 - 2)
    { "instType" => inst.end_with?("-SWAP") ? "SWAP" : "SPOT", "instId" => inst, "last" => last, "lastSz" => "1", "askPx" => ask, "askSz" => "3",
      "bidPx" => bid, "bidSz" => "2", "open24h" => "60000", "high24h" => "62000", "low24h" => "59000", "ts" => ((at.to_r * 1000).to_i).to_s }
  end

  # `pages` maps instType to the rows (or an HTTP status) OKX answers with.
  def quotes(pages, now: [T0])
    requests = []
    transport = lambda do |uri|
      kind = URI.decode_www_form(uri.query).to_h.fetch("instType")
      requests << [uri.path, kind]
      answer = pages.fetch(kind)
      next [answer, ""] if answer.is_a?(Integer)
      [200, JSON.generate("code" => "0", "msg" => "", "data" => answer)]
    end
    clock = now.dup
    api = Lab::OkxQuotes.new(transport: transport, clock: -> { clock.size > 1 ? clock.shift : clock.first }, monotonic: -> { 0.0 }, sleeper: ->(_) {},
                             throttle: { lock: Mutex.new, last_request_at: nil })
    [api, requests]
  end

  def test_a_known_contract_gets_its_okx_quote_with_okxs_update_time_and_the_lab_fetch_time
    api, requests = quotes({ "SWAP" => [ticker("ETH-USDT-SWAP", last: "3000"), ticker("BTC-USDT-SWAP")] })
    quote = api.quote("BTC-USDT-SWAP")
    assert_equal [["/api/v5/market/tickers", "SWAP"]], requests
    assert_equal ["fresh", nil, "61000.5", "61000.4", "61000.6"], quote.values_at("status", "reason", "last", "bid", "ask")
    assert_equal ["2026-11-30T11:59:58.000Z", "2026-11-30T12:00:00.000Z", "2.000", "okx.market.tickers"],
                 quote.values_at("exchange_updated_at", "fetched_at", "age_seconds", "source")
  end

  def test_one_request_per_instrument_type_serves_many_contracts_and_is_cached_briefly
    api, requests = quotes({ "SWAP" => [ticker("ETH-USDT-SWAP"), ticker("BTC-USDT-SWAP")], "SPOT" => [ticker("BTC-USDT")] })
    result = api.quotes(%w[BTC-USDT-SWAP ETH-USDT-SWAP BTC-USDT BTC-USDT-SWAP])
    assert_equal %w[BTC-USDT-SWAP ETH-USDT-SWAP BTC-USDT], result.keys
    assert_equal %w[fresh fresh fresh], result.values.map { |item| item["status"] }
    api.quote("ETH-USDT-SWAP")
    assert_equal [["/api/v5/market/tickers", "SWAP"], ["/api/v5/market/tickers", "SPOT"]], requests
  end

  def test_refresh_reads_a_new_ticker_instead_of_reusing_the_cached_quote
    pages = { "SWAP" => [ticker("BTC-USDT-SWAP")] }
    api, requests = quotes(pages)
    assert_equal "61000.4", api.quote("BTC-USDT-SWAP")["bid"]
    pages["SWAP"] = [ticker("BTC-USDT-SWAP", bid: "61000.3")]
    assert_equal "61000.3", api.quotes(["BTC-USDT-SWAP"], refresh: true).fetch("BTC-USDT-SWAP")["bid"]
    assert_equal 2, requests.size
  end

  def test_a_quote_okx_has_not_updated_for_a_minute_is_stale_and_says_so
    api, = quotes({ "SWAP" => [ticker("BTC-USDT-SWAP", at: T0 - 61), ticker("ETH-USDT-SWAP", at: T0 - 60)] })
    result = api.quotes(%w[BTC-USDT-SWAP ETH-USDT-SWAP])
    assert_equal ["stale", "not_updated", "61000.5", "61.000", 60], result["BTC-USDT-SWAP"].values_at("status", "reason", "last", "age_seconds", "stale_after_seconds")
    assert_equal "fresh", result["ETH-USDT-SWAP"]["status"]
  end

  def test_a_cached_quote_turns_stale_when_it_is_served_later
    api, = quotes({ "SWAP" => [ticker("BTC-USDT-SWAP", at: T0 - 58)] }, now: [T0, T0, T0 + 4])
    assert_equal "fresh", api.quote("BTC-USDT-SWAP")["status"]
    later = api.quote("BTC-USDT-SWAP")
    assert_equal ["stale", "62.000", "2026-11-30T12:00:00.000Z"], later.values_at("status", "age_seconds", "fetched_at")
  end

  def test_an_unreachable_unlisted_or_malformed_quote_is_unavailable_with_no_price
    down, = quotes({ "SWAP" => 503 })
    quote = down.quote("BTC-USDT-SWAP")
    assert_equal ["unavailable", "upstream_unavailable", nil, nil, nil], quote.values_at("status", "reason", "last", "exchange_updated_at", "fetched_at")
    assert_equal "upstream_rate_limited", quotes({ "SWAP" => 429 }).first.quote("BTC-USDT-SWAP")["reason"]
    assert_equal "upstream_data_error", quotes({ "SWAP" => 404 }).first.quote("BTC-USDT-SWAP")["reason"]

    api, = quotes({ "SWAP" => [ticker("ETH-USDT-SWAP", last: "abc"), ticker("SOL-USDT-SWAP", bid: "2", ask: "1"), ticker("DOGE-USDT-SWAP", bid: "", ask: "")] })
    result = api.quotes(%w[BTC-USDT-SWAP ETH-USDT-SWAP SOL-USDT-SWAP DOGE-USDT-SWAP])
    assert_equal [%w[unavailable not_listed], %w[unavailable invalid_ticker], %w[unavailable invalid_ticker], ["fresh", nil]],
                 result.values.map { |item| item.values_at("status", "reason") }
    assert_equal "2026-11-30T12:00:00.000Z", result["BTC-USDT-SWAP"]["fetched_at"]
    assert_equal [nil, nil], result["DOGE-USDT-SWAP"].values_at("bid", "ask"), "an empty side of the book stays empty"
  end

  def test_instruments_are_validated_before_any_request
    api, requests = quotes({})
    assert_raises(ArgumentError) { api.quote("btc usdt") }
    assert_raises(ArgumentError) { api.quotes(["../x"]) }
    assert_empty requests
  end

  def call(app, query)
    status, _, output = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/market/quote", "QUERY_STRING" => query,
                                 "HTTP_AUTHORIZATION" => "Bearer test-secret", "rack.input" => StringIO.new(""))
    [status, JSON.parse(output.join)]
  end

  def test_http_quote_is_private_and_validated
    api, = quotes({ "SWAP" => [ticker("BTC-USDT-SWAP")] })
    app = Lab::HTTPApp.new(token: "test-secret", store: nil, market_quotes: api)
    status, body = call(app, "instrument=BTC-USDT-SWAP")
    assert_equal [200, "fresh", "61000.5"], [status, body.dig("data", "status"), body.dig("data", "last")]
    assert_equal 422, call(app, "instrument=bad").first
    assert_equal 422, call(app, "instrument=BTC-USDT-SWAP&x=1").first
    assert_equal 422, call(app, "").first
    unauthorized, = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/market/quote", "QUERY_STRING" => "instrument=BTC-USDT-SWAP",
                             "HTTP_AUTHORIZATION" => "Bearer wrong", "rack.input" => StringIO.new(""))
    assert_equal 401, unauthorized
  end
end
