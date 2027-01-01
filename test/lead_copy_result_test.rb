# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/lead_copy_result"

class LeadCopyResultTest < Minitest::Test
  Result = ZeroXDA::TradingLab::LeadCopyResult
  NOW = Time.utc(2027, 1, 2, 12)

  # The leader enters at 100. The copy enters at the lab's ask 100.5 and leaves at the lab's bid.
  def position(trader, bid, status: "closed", age: 3600, **changes)
    opened = NOW - age
    { "unique_code" => "T#{trader}", "status" => status, "side" => "long", "open_price" => "100", "close_price" => bid,
      "mark_price" => bid, "last_seen_at" => (NOW - 30).iso8601, "exchange_opened_at" => (opened - 300).iso8601, "entry_observed_at" => opened.iso8601,
      "exchange_closed_at" => (NOW - 400).iso8601, "exit_observed_at" => (NOW - 60).iso8601,
      "entry_quote" => { "status" => "fresh", "bid" => "100.4", "ask" => "100.5", "last" => "100.5" },
      "exit_quote" => { "status" => "fresh", "bid" => bid, "ask" => bid, "last" => bid } }.merge(changes.transform_keys(&:to_s))
  end

  def call(rows, since: NOW - 7200)
    Result.call(rows, now: NOW, since: since)
  end

  def test_the_result_shows_what_delay_and_fees_take_from_the_leader
    together = call((0...20).map { |index| position(index % 5, "100.5") })["all"]["together"]
    # The leader made 0.5%, the copy bought and sold at the same price and paid two fees of 0.05%.
    assert_equal({ "trades" => 20, "eligible" => 20, "traders" => 5, "effective_traders" => 5.0, "episodes" => 1, "wins" => 0, "leader" => 0.5, "before_fees" => 0.0, "after_fees" => -0.1, "reach" => nil,
                   "median" => -0.1, "worst" => -0.1, "verdict" => "too few episodes" }, together)
  end

  def test_losers_kept_open_count_at_the_last_mark
    rows = (0...20).map { |index| position(index % 5, "103") } + (0...20).map { |index| position(index % 5, "90", status: "open") }
    all = call(rows)["all"]
    assert_equal [2.388, "indicative marks"], all["closed"].values_at("after_fees", "verdict")
    # 90 / 100.5 - 1, less 0.1%
    assert_equal [-10.548, 0], all["open"].values_at("after_fees", "wins")
    assert_equal(-4.08, all["together"]["after_fees"])
  end

  def test_what_cannot_be_priced_is_counted_by_reason
    rows = [position(1, "101", status: "close_unconfirmed"), position(1, "101", status: "close_pending"),
            position(1, "101", status: "open", last_seen_at: (NOW - 601).iso8601), position(1, "101", status: "open", mark_price: nil),
            position(1, "101", entry_quote: nil), position(1, "101", exchange_opened_at: (NOW - 90_000).iso8601)]
    all = call(rows)["all"]
    assert_equal({ "close_not_confirmed" => 2, "late_entry" => 1, "no_entry_quote" => 1, "no_exit_quote" => 2 }, all["unmeasured"])
    assert_equal({ "trades" => 0, "eligible" => 6, "traders" => 0, "verdict" => "too few trades" }, all["together"])
  end

  def test_the_window_holds_the_positions_opened_in_it
    result = call([position(1, "101"), position(2, "101", age: 90_000)])
    assert_equal [1, 2], [result["window"]["openings"], result["all"]["openings"]]
    assert_equal (NOW - 90_000).iso8601, result["all"]["first_opening"]
  end

  def test_one_trader_cannot_prove_the_rest
    many = (0...100).map { |index| position(index < 96 ? 0 : index, index < 96 ? "110" : "100") }
    assert_equal "too few traders", call(many)["all"]["together"]["verdict"]
    assert_equal "too few trades", call((0...100).map { |index| position(index % 4, "110") })["all"]["together"]["verdict"]
    assert_equal({ "insufficient_data" => 4, "rarely_misses" => 1 }, call(many)["all"]["trader_verdicts"])
  end

  def test_overlapping_cross_trader_copies_are_one_episode
    rows = (0...20).map { |index| position(index % 5, "110") }
    report = call(rows)["all"]["together"]
    assert_equal [1, nil, "too few episodes"], report.values_at("episodes", "reach", "verdict")
  end

  def test_separated_episodes_allow_only_an_indicative_verdict
    rows = (0...10).flat_map do |day|
      age = 3600 + day * 172_800
      finish = NOW - age + 1800
      (0...5).map do |trader|
        position(trader, "110", age: age, exit_observed_at: finish.iso8601, exchange_closed_at: (finish - 60).iso8601)
      end
    end
    assert_equal [10, "indicative gain"], call(rows)["all"]["together"].values_at("episodes", "verdict")
    # A position spanning otherwise separated episodes unifies all their market exposure.
    rows << position(5, "110", age: 3600 + 9 * 172_800)
    assert_equal [1, "too few episodes"], call(rows)["all"]["together"].values_at("episodes", "verdict")
  end

  def test_unresolved_positions_block_population_verdicts
    rows = (0...20).map { |index| position(index % 5, "110") }
    rows += (0...50).map { |index| position(index % 5, "90", status: "open", last_seen_at: (NOW - 601).iso8601) }
    rows += (0...50).map { |index| position(index % 5, "90", status: "close_pending") }
    all = call(rows)["all"]
    assert_equal [20, 120, "insufficient coverage"], all["together"].values_at("trades", "eligible", "verdict")
    assert_equal "insufficient coverage", all["closed"]["verdict"]
    assert_equal({"close_not_confirmed" => 50, "no_exit_quote" => 50}, all["unmeasured"])
  end

  def test_mark_is_indicative_and_a_last_price_cannot_replace_an_exit_side
    rows = (0...20).map { |index| position(index % 5, "101", status: "open", exit_quote: nil) }
    all = call(rows)["all"]
    assert_equal [0.398, "indicative marks"], all["together"].values_at("after_fees", "verdict")
    closed = (0...20).map do |index|
      position(index % 5, "101", exit_quote: { "status" => "fresh", "bid" => "99.9", "ask" => "102", "last" => "101" })
    end
    assert_equal(-0.697, call(closed)["all"]["together"]["after_fees"])
    closed.first["exit_quote"].delete("bid")
    assert_equal({"no_exit_side" => 1}, call(closed)["all"]["unmeasured"])
  end

  def test_an_empty_history_has_no_result
    assert_equal [0, nil, {}], call([])["all"].values_at("openings", "first_opening", "trader_verdicts")
  end

  def test_the_answer_names_no_trader_and_stays_short
    json = JSON.generate(call((0...400).map { |index| position(index % 40, (90 + index % 21).to_s, status: index.odd? ? "open" : "closed") }))
    refute_match(/"T\d|100\.5/, json)
    assert_operator json.bytesize, :<, 2_200
  end
end
