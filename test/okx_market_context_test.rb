# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/okx_market_context"
require_relative "../lib/zero_x_da/trading_lab/http_app"

class OkxMarketContextTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  NOW = 1_796_137_300_000
  DAY = 86_400_000
  HOUR = 3_600_000

  def ms(offset = 0) = (NOW + offset).to_s

  def ticker(last: "61000", open: "60000") = [{ "last" => last, "open24h" => open, "high24h" => "62000", "low24h" => "59000", "ts" => ms }]

  def funding(rate: "0.0001") = [{ "fundingRate" => rate, "fundingTime" => ms(-100_000), "nextFundingTime" => ms(28_700_000), "ts" => ms }]

  def open_interest = [{ "instId" => "BTC-USDT-SWAP", "oiUsd" => "2000000000.5", "ts" => ms }]

  # Hourly rows newest first, like OKX: the latest one and the one 24 hours before it carry the values.
  def series(latest, before) = [[ms, latest.to_s, "1"], [ms(-HOUR), "9", "1"], [ms(-DAY), before.to_s, "1"]]


  # `answers` maps a path to rows, an Integer HTTP status or an OKX error code string.
  def context(answers = {})
    requests = []
    defaults = { "/api/v5/market/ticker" => ticker, "/api/v5/public/funding-rate" => funding, "/api/v5/public/open-interest" => open_interest,
                 "/api/v5/rubik/stat/contracts/long-short-account-ratio" => series("2.0", "3.0"),
                 "/api/v5/rubik/stat/contracts/open-interest-volume" => series("110", "100") }
    transport = lambda do |uri|
      requests << [uri.path, URI.decode_www_form(uri.query).to_h]
      answer = defaults.merge(answers).fetch(uri.path)
      next [answer, ""] if answer.is_a?(Integer)
      next [200, JSON.generate("code" => answer, "msg" => "x", "data" => [])] if answer.is_a?(String)
      [200, JSON.generate("code" => "0", "msg" => "", "data" => answer)]
    end
    api = Lab::OkxMarketContext.new(transport: transport, clock: -> { Time.utc(2026, 12, 1, 15, 0, 0) }, monotonic: -> { 0.0 }, sleeper: ->(_) {})
    [api, requests]
  end

  def test_a_swap_gets_the_move_funding_open_interest_and_the_account_ratio
    api, requests = context
    result = api.context("BTC-USDT-SWAP")
    assert_equal ["ok", "okx.public", {}], [result["status"], result["source"], result["unavailable"]]
    assert_equal ["61000.0", "60000.0", "0.016667"], result["change_24h"].values_at("last", "open_24h", "change")
    assert_equal ["0.0001", "8.0"], result["funding"].values_at("rate", "interval_hours")
    assert_equal ["2000000000.5", "0.1"], result["open_interest"].values_at("contract_usd", "coin_total_usd_change_24h")
    assert_equal ["2.0", "3.0"], result["account_ratio"].values_at("long_short_ratio", "long_short_ratio_24h_before")
    assert_equal({ "ccy" => "BTC", "period" => "1H" }, requests.assoc("/api/v5/rubik/stat/contracts/long-short-account-ratio").last)
  end

  def test_a_spot_pair_gets_only_the_move_and_says_why_the_rest_is_missing
    api, requests = context
    result = api.context("BTC-USDT")
    assert_equal "ok", result["status"]
    assert_nil result["funding"]
    assert_equal %w[account_ratio funding open_interest], result["unavailable"].keys.sort
    assert_equal ["not_applicable"], result["unavailable"].values.uniq
    assert_equal ["/api/v5/market/ticker"], requests.map(&:first)
  end

  def test_a_section_okx_cannot_give_is_null_and_named_and_the_others_still_answer
    api, = context("/api/v5/public/funding-rate" => 503, "/api/v5/rubik/stat/contracts/long-short-account-ratio" => "51012")
    result = api.context("BTC-USDT-SWAP")
    assert_equal "partial", result["status"]
    assert_nil result["funding"]
    assert_nil result["account_ratio"]
    assert_equal({ "funding" => "upstream_unavailable", "account_ratio" => "not_listed" }, result["unavailable"])
    assert_equal "61000.0", result["change_24h"]["last"]
  end

  def test_a_missing_hour_a_day_earlier_gives_no_change_instead_of_a_guess
    rows = [[ms, "110", "1"], [ms(-HOUR), "105", "1"]]
    api, = context("/api/v5/rubik/stat/contracts/open-interest-volume" => rows)
    assert_nil api.context("BTC-USDT-SWAP")["open_interest"]["coin_total_usd_change_24h"]
  end

  def test_a_malformed_ticker_makes_only_that_section_unavailable
    api, = context("/api/v5/market/ticker" => [{ "last" => "x", "open24h" => "1", "ts" => ms }])
    result = api.context("BTC-USDT-SWAP")
    assert_equal "upstream_data_error", result["unavailable"]["change_24h"]
    assert_equal "0.0001", result["funding"]["rate"]
  end

  def test_the_answer_is_cached_so_a_second_read_makes_no_request
    api, requests = context
    api.context("BTC-USDT-SWAP")
    count = requests.size
    api.context("BTC-USDT-SWAP")
    assert_equal count, requests.size
  end

  def test_the_per_coin_statistics_are_shared_by_every_contract_of_the_coin
    api, requests = context
    api.context("BTC-USDT-SWAP")
    api.context("BTC-USD-SWAP")
    assert_equal 1, requests.count { |path, _| path.include?("long-short-account-ratio") }
  end

  def test_a_bad_instrument_is_refused_before_any_request
    api, requests = context
    assert_raises(ArgumentError) { api.context("../x") }
    assert_empty requests
  end

  def call(app, query, token: "test-secret")
    status, _, output = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/market/context", "QUERY_STRING" => query,
                                 "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
    [status, JSON.parse(output.join)]
  end

  def test_http_context_is_private_and_validated
    api, = context
    app = Lab::HTTPApp.new(token: "test-secret", store: nil, market_context: api)
    status, body = call(app, "instrument=BTC-USDT-SWAP")
    assert_equal [200, "ok", "0.0001"], [status, body["status"], body.dig("data", "funding", "rate")]
    assert_equal 422, call(app, "instrument=bad").first
    assert_equal 422, call(app, "instrument=BTC-USDT-SWAP&x=1").first
    assert_equal 422, call(app, "").first
    assert_equal 401, call(app, "instrument=BTC-USDT-SWAP", token: "wrong").first
  end
end
