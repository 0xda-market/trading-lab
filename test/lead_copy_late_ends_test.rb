# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/lead_copy_late_ends"

class LeadCopyLateEndsTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  NOW = Time.utc(2027, 1, 1, 12, 0, 0)
  CODE = "757CC8A7D7FAC010"

  # Answers by position id; an exception is raised.
  Okx = Struct.new(:answers, :asked) do
    def ending(_code, id)
      (self.asked ||= []) << id
      answer = answers[id]
      answer.is_a?(Exception) ? raise(answer) : answer
    end
  end

  History = Struct.new(:prices) do
    def price(instrument, at) = prices[[instrument, at]] || raise(Lab::OkxMarkHistory::Missing)
  end

  def row(id, **changes)
    opened = NOW - 86_400
    { "unique_code" => CODE, "sub_position_id" => id, "instrument" => "BTC-USDT-SWAP", "status" => "open", "side" => "long", "open_price" => "100",
      "mark_price" => "150", "last_seen_at" => (NOW - 80_000).iso8601, "exchange_opened_at" => (opened - 300).iso8601, "entry_observed_at" => opened.iso8601,
      "entry_quote" => { "status" => "fresh", "bid" => "100", "ask" => "100", "last" => "100" }, "exit_quote" => nil }.merge(changes.transform_keys(&:to_s))
  end

  def closed(at, price = "103")
    { "status" => "closed", "sub_position_id" => "1", "closed_at_ms" => at.to_i * 1000, "closed_at" => at.iso8601(3), "close_price" => price }
  end

  def call(rows, answers, prices = {})
    @okx = Okx.new(answers)
    Lab::LeadCopyLateEnds.new(okx: @okx, history: History.new(prices)).call(rows, now: NOW)
  end

  def test_a_close_nobody_saw_is_left_at_the_mark_after_the_usual_delay
    left = NOW - 3600
    rows, counts = call([row("1")], { "1" => closed(left) }, { ["BTC-USDT-SWAP", (left.to_i + 360) * 1000] => BigDecimal("102") })
    copy = Lab::LeadCopyResult.copy(rows.first, NOW)
    # Out at 102 after two fees; the trader at 103.
    assert_equal ["estimated", "0.019", "0.03", 86_400 - 3600 + 360], copy.values_at("end", "follower_return", "leader_return", "held")
    assert_equal({ "closed" => 1 }, counts)
    all = Lab::LeadCopyResult.call(rows, now: NOW, since: NOW - 100)["all"]
    assert_equal [1, 0, 1], [all["estimated"]["trades"], all["quoted"]["trades"], all["together"]["trades"]]
  end

  def test_a_position_still_open_is_valued_now
    answers = { "1" => { "status" => "open", "mark_price" => "150" } }
    history = History.new({ ["BTC-USDT-SWAP", NOW.to_i * 1000] => BigDecimal("90") })
    rows, counts = Lab::LeadCopyLateEnds.new(okx: Okx.new(answers), history: history).call([row("1")], now: NOW + 49)
    assert_equal 86_400, Lab::LeadCopyResult.copy(rows.first, NOW + 49)["held"]
    assert_equal ["marked", "-0.101"], Lab::LeadCopyResult.copy(rows.first, NOW).values_at("end", "follower_return")
    assert_equal({ "open" => 1 }, counts)
  end

  def test_exact_minute_and_fractional_delay_do_not_use_an_early_price
    exact = closed(NOW - 330)
    later = exact.merge("closed_at_ms" => exact["closed_at_ms"] + 1)
    rows, counts = call([row("1"), row("2")], { "1" => exact, "2" => later }, { ["BTC-USDT-SWAP", NOW.to_i * 1000] => BigDecimal("101") })
    assert_equal %w[estimated unknown], rows.map { |item| Lab::LeadCopyResult.copy(item, NOW)["end"] }
    assert_equal({ "closed" => 1, "closed_just_now" => 1 }, counts)
  end

  def test_price_endpoint_refusals_stop_recovery
    client = Object.new
    client.define_singleton_method(:data) { |*| raise Lab::OkxPublic::Error, "HTTP 403" }
    rows = (1..8).map { |id| row(id.to_s) }
    okx = Okx.new(rows.to_h { |item| [item["sub_position_id"], closed(NOW - 3600)] })
    _, counts = Lab::LeadCopyLateEnds.new(okx: okx, history: Lab::OkxMarkHistory.new(okx: client)).call(rows, now: NOW)
    assert_equal({ "failed" => 5, "not_asked" => 3 }, counts)
  end

  def test_what_okx_does_not_say_stays_unknown
    answers = { "1" => nil, "2" => Lab::OkxPublic::Error.new("x"), "3" => closed(NOW - 3600), "4" => closed(NOW - 60), "5" => { "status" => "open", "mark_price" => nil },
                "6" => Lab::ResearchStore::Unavailable.new("x") }
    before = answers.keys.map { |id| row(id) }
    rows, counts = call(before, answers)
    assert_equal before, rows
    assert_equal({ "closed_just_now" => 1, "closed_without_price" => 1, "failed" => 2, "not_found" => 1, "open_without_price" => 1 }, counts)
  end

  def test_only_copies_without_an_end_are_asked_about
    rows = [row("1", last_seen_at: (NOW - 60).iso8601), row("2", entry_quote: nil), row("3", status: "close_unconfirmed"), row("4")]
    result, = call(rows, {})
    assert_equal ["4"], @okx.asked
    assert_equal rows, result
  end

  def test_the_lookups_are_bounded_and_the_rest_is_said
    _, counts = call((1..260).map { |id| row(id.to_s) }, {})
    assert_equal({ "not_found" => 250, "not_asked" => 10 }, counts)
    assert_equal %w[260 11], @okx.asked.minmax_by { |id| -id.to_i }
  end

  def test_a_refusing_okx_is_left_alone
    refused = (1..20).to_h { |id| [id.to_s, Lab::OkxPublic::Error.new("OKX responded with HTTP 403")] }
    answers = refused.merge("18" => nil)
    _, counts = call((1..20).map { |id| row(id.to_s) }, answers)
    # 20 and 19 fail, 18 answers, then five in a row fail.
    assert_equal({ "failed" => 7, "not_found" => 1, "not_asked" => 12 }, counts)
  end
end

class OkxEndingTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  CODE = "757CC8A7D7FAC010"
  CLOSED = { "subPosId" => "41", "uniqueCode" => CODE, "closeTime" => "1798760230296", "closeAvgPx" => "33.61" }.freeze
  OPEN = { "subPosId" => "41", "uniqueCode" => CODE, "posSide" => "long", "instId" => "BTC-USDT-SWAP", "openTime" => "1798760000000", "markPx" => "50", "subPos" => "1" }.freeze

  def ending(past, current)
    @queries = []
    transport = lambda do |uri|
      @queries << uri.to_s
      [200, JSON.generate("code" => "0", "data" => uri.path.end_with?("history") ? past : current)]
    end
    Lab::OkxLeadTraders.new(transport: transport, sleeper: ->(_) {}).ending(CODE, "41")
  end

  def test_one_row_below_the_next_id_tells
    assert_equal ["closed", 1_798_760_230_296, "33.61"], ending([CLOSED], []).values_at("status", "closed_at_ms", "close_price")
    assert_equal 1, @queries.size
    assert_includes @queries.first, "after=42&limit=1"
    assert_equal %w[open 50.0], ending([CLOSED.merge("closeTime" => "")], [OPEN]).values_at("status", "mark_price")
  end

  def test_another_position_is_no_answer
    assert_nil ending([CLOSED.merge("subPosId" => "40")], [OPEN.merge("subPosId" => "39")])
    assert_nil ending([], [])
    assert_raises(Lab::OkxPublic::Error) { ending([CLOSED.merge("uniqueCode" => "x")], []) }
  end
end
