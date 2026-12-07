# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/okx_lead_traders"

class OkxPositionsTest < Minitest::Test
  Lead = ZeroXDA::TradingLab::OkxLeadTraders
  CODE = "9A8534AB09862774"

  # Documented example row from public-subpositions-history, with overrides.
  def row(id, opened: "1697698048031", **overrides)
    { "ccy" => "USDT", "closeAvgPx" => "28385.9", "closeTime" => (opened.to_i + 1000).to_s, "instId" => "BTC-USDT-SWAP",
      "instType" => "SWAP", "lever" => "20", "margin" => "4.245285", "mgnMode" => "isolated", "openAvgPx" => "28301.9",
      "openTime" => opened, "pnl" => "0.252", "pnlRatio" => "0.05935997229868", "posSide" => "long", "subPos" => "3",
      "subPosId" => id.to_s, "uniqueCode" => CODE }.merge(overrides.transform_keys(&:to_s))
  end

  def client(pages)
    requests = []
    transport = lambda do |uri|
      requests << URI.decode_www_form(uri.query).to_h
      [200, JSON.generate("code" => "0", "msg" => "", "data" => pages.shift || [])]
    end
    [Lead.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil }), requests]
  end

  def test_seven_day_return_is_okx_latest_cumulative_value
    days = [{ "beginTs" => "1765036800000", "pnl" => "10.5", "pnlRatio" => "0.21" },
            { "beginTs" => "1764950400000", "pnl" => "4", "pnlRatio" => "0.08" }]
    api, requests = client([days])
    assert_equal({ "pnl" => "10.5", "pnl_ratio" => "0.21", "as_of" => "2025-12-06T16:00:00.000Z" }, api.seven_day_return(CODE))
    assert_equal({ "instType" => "SWAP", "uniqueCode" => CODE, "lastDays" => "1" }, requests.first)
    assert_nil client([[]]).first.seven_day_return(CODE)
  end

  def test_normalizes_and_sorts_oldest_first
    api, requests = client([[row(2, opened: "1697698049000"), row(1, posSide: "net", subPos: "-3", lever: "3E+1")]])
    positions = api.positions(CODE)
    assert_equal({ "instType" => "SWAP", "uniqueCode" => CODE, "limit" => "100" }, requests.first)
    assert_equal %w[1 2], positions.map { |position| position["sub_position_id"] }
    first = positions.first
    assert_equal ["short", "30.0", "28301.9", "28385.9"], first.values_at("side", "leverage", "open_price", "close_price")
    assert_equal "2023-10-19T06:47:28.031Z", first["opened_at"]
  end

  def test_pages_backwards_with_the_oldest_sub_position_id
    full = (101..200).map { |id| row(id, opened: (1_697_698_000_000 + id).to_s) }
    api, requests = client([full, [row(5)]])
    assert_equal 101, api.positions(CODE).size
    assert_equal "101", requests[1]["after"]
    _, single = client([[row(1)]]).tap { |a, _| a.positions(CODE, max_pages: 1) }
    assert_equal 1, single.size
  end

  def test_history_distinguishes_exhaustion_from_page_limit
    full = (1..100).map { |id| row(id) }
    api, = client([full])
    coverage = api.position_history(CODE, max_pages: 1).fetch("coverage")
    assert_equal ["page_limit_reached", 100, 1, false], coverage.values_at("pagination", "retrieved", "pages_fetched", "total_history_known")
    api, = client([full, []])
    history = api.position_history(CODE)
    assert_equal ["exhausted", 100, 2, false], history.fetch("coverage").values_at("pagination", "retrieved", "pages_fetched", "total_history_known")
    api, = client([[]])
    assert_equal({ "from" => nil, "to" => nil }, api.position_history(CODE).dig("coverage", "retrieved_period"))
  end

  def test_identical_repeated_page_stops_with_explicit_incomplete_coverage
    full = (1..100).map { |id| row(id) }
    api, requests = client([full, full.reverse, [row(101)]])
    history = api.position_history(CODE)
    assert_equal 100, history.fetch("positions").size
    assert_equal ["pagination_stalled", 2, false], history.fetch("coverage").values_at("pagination", "pages_fetched", "total_history_known")
    assert_equal 2, requests.size
    conflicting, = client([full, full.map { |item| item.merge("closeAvgPx" => "30000") }])
    assert_raises(Lead::Error) { conflicting.position_history(CODE) }
  end

  def test_empty_close_time_is_excluded_even_with_a_reported_close_price
    api, = client([[row(1), row(2, closeTime: "", closeAvgPx: "28385.9"), row(3)]])
    history = api.position_history(CODE)
    assert_equal %w[1 3], history.fetch("positions").map { |item| item["sub_position_id"] }
    assert_equal [3, 2, 1, "exhausted"], history.fetch("coverage").values_at("unique_history_rows", "retrieved", "excluded_without_close_time", "pagination")
    api, = client([[row(1, closeTime: "")]])
    assert_empty api.position_history(CODE).fetch("positions")
    bad, = client([[row(1, closeTime: nil)]])
    assert_raises(Lead::Error) { bad.position_history(CODE) }
    wrong, = client([[row(1, closeTime: "", uniqueCode: "BBBBBBBBBBBBBBBB")]])
    assert_raises(Lead::Error) { wrong.position_history(CODE) }
  end

  def test_every_row_with_a_close_time_is_a_close_and_one_without_a_price_is_left_unpriced
    api, = client([[row(1), row(2, closeAvgPx: ""), row(3, closeTime: "")]])
    history = api.position_history(CODE)
    assert_equal %w[1], history.fetch("positions").map { |item| item["sub_position_id"] }
    assert_equal [["1", "28385.9"], ["2", nil]], history.fetch("closes").map { |item| item.values_at("sub_position_id", "close_price") }
    assert_equal history.fetch("positions").first["closed_at"], history.fetch("closes").first["closed_at"]
    assert_equal [1, 1], history.fetch("coverage").values_at("excluded_without_close_time", "excluded_without_close_price")
    [{ closeAvgPx: "0" }, { closeAvgPx: "abc" }].each do |override|
      bad, = client([[row(1, **override)]])
      assert_raises(Lead::Error, override.inspect) { bad.position_history(CODE) }
    end
  end

  def test_realized_only_when_requested_and_in_usdt
    entries = [row(1, pnl: "-1.20"), row(2, pnl: "", closeAvgPx: ""), row(3, ccy: "BTC")]
    api, = client([entries, entries])
    assert api.position_history(CODE).fetch("closes").none? { |item| item.key?("pnl_usdt") }
    actual = api.position_history(CODE, max_pages: 1, include_realized: true)
    assert_equal ["-1.2", nil, nil], actual.fetch("closes").map { |item| item.fetch("pnl_usdt") }
  end

  def test_open_rows_do_not_shorten_pagination_or_hide_conflicts
    full = (101..200).map { |id| row(id) }
    full[0] = row(101, closeTime: "")
    api, requests = client([full, [row(5)]])
    history = api.position_history(CODE)
    assert_equal "101", requests[1]["after"]
    assert_equal [101, 100, 1], history.fetch("coverage").values_at("unique_history_rows", "retrieved", "excluded_without_close_time")
    duplicate, = client([full, [row(101)]])
    assert_raises(Lead::Error) { duplicate.position_history(CODE) }
  end

  def test_validation_diagnostics_are_safe
    api, = client([[row(1, closeTime: "private-value")]])
    error = assert_raises(Lead::Error) { api.position_history(CODE) }
    assert_equal({ "stage" => "position_history", "reason" => "invalid_closeTime" }, error.diagnostic)
    error = Lead::Error.new("OKX error 51000: private-value")
    assert_equal({ "stage" => "unknown", "reason" => "okx_code_51000" }, error.diagnostic)
    refute_includes error.diagnostic.to_s, "private-value"
  end

  def test_rejects_untrusted_rows_and_arguments
    api, = client([])
    assert_raises(ArgumentError) { api.positions("../x") }
    assert_raises(ArgumentError) { api.positions(CODE, max_pages: 4) }
    [{ uniqueCode: "BBBBBBBBBBBBBBBB" }, { posSide: "flat" }, { openAvgPx: "0" }, { instId: "BTC/USDT" },
     { closeTime: "1697698000000" }, { subPosId: "x1" }].each do |override|
      bad, = client([[row(1, **override)]])
      assert_raises(Lead::Error, override.inspect) { bad.positions(CODE) }
    end
    duplicate, = client([(1..100).map { |id| row(id) }, [row(1)]])
    assert_raises(Lead::Error) { duplicate.positions(CODE) }
  end
end
