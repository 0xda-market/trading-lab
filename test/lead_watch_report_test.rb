# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/zero_x_da/trading_lab/lead_watch_notifications"
require_relative "../lib/zero_x_da/trading_lab/lead_watch_store"
require_relative "../lib/zero_x_da/trading_lab/lead_watch_report"

# Runs against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the
# trading_lab schema, so point it only at a disposable database).
class LeadWatchReportTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  CODE = "CEB867A1A00B6682"
  ALICE = "a" * 64
  BOB = "b" * 64
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 12, 7, 12, 0, 0)

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    okx = Object.new
    okx.define_singleton_method(:current_positions) { |_code| { "positions" => [], "complete" => true } }
    @notes = Lab::LeadWatchNotifications.new(@store, okx: okx, clock: -> { T0 + 300 })
    @watch = Lab::LeadWatchStore.new(@store)
    @misses = {}
    yield
  end

  def position(id, opened_at)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "20.0",
      "open_price" => "100.0", "size" => "1.0", "margin" => "5.0", "mark_price" => "101.0", "unrealized_pnl" => "1.0",
      "opened_at_ms" => (opened_at.to_f * 1000).to_i, "opened_at" => opened_at.iso8601(3) }
  end

  def observe(positions, at)
    @watch.observe(CODE, positions, at, complete: true, misses: @misses)
  end

  def close(id, at)
    @watch.confirm_close(CODE, { "sub_position_id" => id.to_s, "closed_at" => (at - 80).iso8601(3), "close_price" => "101.0" }, at)
  end

  # Position 1 was already open when the trader was first read, 2 opened fresh, 3 was seen late. All three
  # close; Alice has followed the trader since before all of them and Bob only watches position 2 (he joined after its opening).
  def seed
    @store.with do |db|
      db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, 'Trader', $3)",
                     [ALICE, CODE, (T0 - 86_400).iso8601])
    end
    one = position(1, T0 - 7200)
    two = position(2, T0 + 50)
    three = position(3, T0 - 940)
    observe([one], T0)
    observe([one, two], T0 + 60)
    # Only a follower can watch a position; Bob stops following the trader but keeps watching it.
    @notes.subscribe(BOB, CODE, "Trader")
    @notes.position_watch(BOB, CODE, "2", remove: false)
    @notes.unsubscribe(BOB, CODE)
    observe([one, two, three], T0 + 120)
    observe([three], T0 + 180)
    observe([three], T0 + 240)
    [1, 2].each { |id| close(id, T0 + 250) }
    opening = @notes.pending(kinds: %w[opened]).first
    @notes.acknowledge([{ "id" => opening.fetch("id").to_i, "outcome" => "sent" }], kinds: %w[opened])
  end

  def test_explains_openings_notifications_and_closes_with_counts_only
    with_database do
      seed
      report = Lab::LeadWatchReport.new(@store, clock: -> { T0 + 300 }).call(hours: 1)

      assert_equal({ "baseline" => 1, "opened" => 2, "disappeared" => 2, "closed" => 2 }, report["events"])
      openings = report["openings"]
      assert_equal 2, openings["recorded"]
      assert_equal({ "fresh" => 1, "late" => 1 }, openings["by_policy"])
      assert_equal({ "n" => 2, "min" => 10, "p50" => 10, "p90" => 1060, "max" => 1060 }, openings["lag_seconds"])
      assert_equal({ "n" => 2, "min" => 60, "p50" => 60, "p90" => 60, "max" => 60 }, openings["gap_seconds"])
      # A close goes only to whoever heard of that position's opening or watches the position.
      assert_equal({ "opened" => { "sent" => 1 }, "closed" => { "undelivered" => 2 } }, report["notifications"])
      assert_equal({ "baseline" => 1, "opened" => 1 }, report["closes"]["confirmed_by_first_sight"])
      assert_equal({ "opening_announced/follows_trader" => 1, "opening_not_announced/watches_position_only" => 1 }, report["closes"]["queued"])
      assert_equal({ "closed" => 2, "open" => 1 }, report["positions"])
      assert_equal({ "watched" => 1, "last_outcome" => { "ok" => 1 }, "never_read_completely" => 0, "read_older_than_gap" => 0,
                     "read_age_seconds" => { "n" => 1, "min" => 60, "p50" => 60, "p90" => 60, "max" => 60 } }, report["traders"])
      assert_equal({ "total" => 1, "traders" => 1 }, report["subscriptions"])
      # Nobody asked OKX for quotes here, so neither opening could be copied: 2 had no price, 3 was seen late first.
      assert_equal [2, { "late_entry" => 1, "no_entry_quote" => 1 }], report["copies"]["all"].values_at("openings", "not_copyable")
      assert_equal report["copies"]["all"].slice("openings", "not_copyable"), report["copies"]["window"].slice("openings", "not_copyable")
    end
  end

  def test_copies_are_priced_from_the_stored_quotes
    with_database do
      seed
      events = @store.with { |db| db.exec("SELECT id, kind FROM trading_lab.lead_position_events WHERE sub_position_id = '2' AND kind IN ('opened', 'disappeared')").to_h { |row| row.values_at("kind", "id") } }
      quote = ->(price) { ["BTC-USDT-SWAP", { "status" => "fresh", "last" => price, "bid" => price, "ask" => price, "fetched_at" => T0.iso8601 }] }
      @watch.record_quotes({ events["opened"] => quote.("100"), events["disappeared"] => quote.("110") }, fallback_at: T0)
      stored = @watch.copies.find { |row| row["sub_position_id"] == "2" }
      assert_equal [T0, T0], stored.values_at("opening_quote_at", "closing_quote_at").map { |at| Time.parse(at) }
      copies = Lab::LeadWatchReport.new(@store, clock: -> { T0 + 300 }).call(hours: 1)["copies"]["all"]
      assert_equal [{ "late_entry" => 1 }, 1, 1], [copies["not_copyable"], copies["quoted"]["trades"], copies["together"]["traders"]]

      # Levered from OKX's own history when one is given, at the leverage of the opening (20x).
      calm = Hash.new { { open: BigDecimal("100"), low: BigDecimal("100"), high: BigDecimal("100") } }
      history = Object.new
      { load: nil, hours: calm, minutes: calm, funding: {}, maintenance: BigDecimal("0.005") }.each { |name, value| history.define_singleton_method(name) { |*| value } }
      report = Lab::LeadWatchReport.new(@store, history: history, clock: -> { T0 + 300 }).call(hours: 1)
      assert_equal [1, 20.0], report["leverage"].values_at("trades", "trader_leverage_median")
      # The levered bank starts when the lab is migrated, after these openings.
      assert_equal [0, 1000.0], report["paper_bank_3x"].values_at("openings", "equity")
    end
  end

  def test_the_window_excludes_older_events_and_nothing_identifies_a_trader_or_owner
    with_database do
      seed
      assert_equal({}, Lab::LeadWatchReport.new(@store, clock: -> { T0 + 4 * 3600 }).call(hours: 1)["events"])
      json = JSON.generate(Lab::LeadWatchReport.new(@store, clock: -> { T0 + 300 }).call(hours: 24))
      [CODE, ALICE, BOB, "BTC-USDT-SWAP"].each { |secret| refute_includes json, secret }
      assert_operator json.bytesize, :<, 4096
    end
  end

  def test_an_empty_store_gives_zero_counts_and_hours_are_bounded
    with_database do
      report = Lab::LeadWatchReport.new(@store, clock: -> { T0 }).call(hours: 24)
      assert_equal [{}, 0, nil], [report["events"], report["openings"]["recorded"], report["openings"]["lag_seconds"]]
      [0, 169, "24", nil].each { |hours| assert_raises(ArgumentError) { Lab::LeadWatchReport.new(@store).call(hours: hours) } }
    end
  end
end
