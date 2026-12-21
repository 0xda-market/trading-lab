# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The freshness policy needs no database. Subscriptions, the outbox, the watcher's targets and
# the HTTP view run against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops
# and rebuilds the trading_lab schema, so point it only at a disposable database).
class LeadWatchNotificationsTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Notes = Lab::LeadWatchNotifications
  CODE = "CEB867A1A00B6682"
  OTHER = "89CB0185A6F9BB72"
  ALICE = "a" * 64
  BOB = "b" * 64
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 28, 12, 0, 0)

  def opened(**overrides)
    { "kind" => "opened", "hidden" => false, "side" => "long", "instrument" => "BTC-USDT-SWAP", "unique_code" => CODE,
      "exchange_opened_at" => (T0 - 30).iso8601(3) }.merge(overrides.transform_keys(&:to_s))
  end

  def eligible(event, observed_at: T0, previous: T0 - 60)
    Notes.eligible(event, observed_at: observed_at, previous_read_at: previous&.iso8601(6))
  end

  # --- freshness policy -----------------------------------------------------------------

  def test_only_a_fresh_readable_opening_may_be_announced
    assert_equal [true, "fresh"], eligible(opened)
    assert_equal [false, "not_an_opening"], eligible(opened(kind: "baseline"))
    assert_equal [false, "hidden"], eligible(opened(hidden: true))
    assert_equal [false, "hidden"], eligible(opened(hidden: "t"))
    assert_equal [false, "no_side"], eligible(opened(side: nil))
    assert_equal [false, "no_instrument"], eligible(opened(instrument: nil))
    assert_equal [false, "no_open_time"], eligible(opened(exchange_opened_at: nil))
    assert_equal [false, "clock_anomaly"], eligible(opened(exchange_opened_at: (T0 + 5).iso8601(3)))
    assert_equal [true, "fresh"], eligible(opened(exchange_opened_at: (T0 - Notes::MAX_LAG_SECONDS).iso8601(3)))
    assert_equal [false, "late"], eligible(opened(exchange_opened_at: (T0 - Notes::MAX_LAG_SECONDS - 1).iso8601(3)))
    assert_equal [false, "first_read"], eligible(opened, previous: nil)
    assert_equal [false, "blind_gap"], eligible(opened, previous: T0 - Notes::MAX_GAP_SECONDS - 1)
  end

  # --- subscriptions, outbox and delivery (real database) -------------------------------

  class FakeOkx
    attr_reader :calls

    def initialize(answers = {})
      @answers = answers
      @calls = []
    end

    def current_positions(code)
      @calls << code
      answer = @answers.fetch(code) { { "positions" => [], "complete" => true } }
      raise answer if answer.is_a?(Exception)
      answer
    end
  end

  # The public ticker as OkxQuotes answers it, with every instrument it was asked for.
  class TickerQuotes
    attr_reader :asked

    def initialize
      @asked = []
    end

    def quote(instrument)
      @asked << instrument
      { "instrument" => instrument, "source" => "okx.market.tickers", "status" => "fresh", "last" => "102.5", "bid" => "102.4", "ask" => "102.6" }
    end
  end

  # Seeding twenty measured trades per test would bury what each test is about. A trader is
  # experienced unless a test says otherwise; the rule itself is tested on the real record below.
  module Experience
    class << self
      attr_accessor :trades
    end

    private

    def trader_record(db, unique_code)
      real = super
      Experience.trades ? real.merge("trades_measured" => Experience.trades) : real
    end
  end
  Notes.prepend(Experience)

  def with_database(okx: FakeOkx.new, trades: 25)
    Experience.trades = trades
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @now = T0
    @okx = okx
    @notes = Notes.new(@store, okx: okx, clock: -> { @now })
    @watch = Lab::LeadWatchStore.new(@store)
    yield
  end

  def position(id, opened_at: T0 - 20, **overrides)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "20.0",
      "open_price" => "100.0", "size" => "1.0", "margin" => "5.0", "mark_price" => "101.0", "unrealized_pnl" => "1.0",
      "opened_at_ms" => opened_at && (opened_at.to_f * 1000).to_i, "opened_at" => opened_at&.iso8601(3) }.merge(overrides.transform_keys(&:to_s))
  end

  def observe(positions, at, code: CODE)
    (@misses ||= Hash.new { |hash, key| hash[key] = {} })
    @watch.observe(code, positions, at, complete: true, misses: @misses[code])
  end

  def test_subscription_replay_uses_only_the_owners_complete_days_of_observation
    with_database do
      finish = Time.now.utc - 60
      @now = finish - 15 * 86400
      @notes.subscribe(ALICE, CODE, "Trader")
      observe([], finish - 14 * 86400)
      observe([], finish)
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: @okx)
      replay = lambda do |owner, days|
        status, _, body = app.call("REQUEST_METHOD" => "POST", "PATH_INFO" => "/v1/watch/subscription-replay",
                                   "HTTP_AUTHORIZATION" => "Bearer test-secret", "HTTP_X_TRADING_WATCH_OWNER" => owner,
                                   "rack.input" => StringIO.new(JSON.generate(unique_code: CODE, budget: "100", days: days)))
        [status, JSON.parse(body.join)]
      end
      assert_equal 404, replay.call(BOB, 14).first
      assert_equal 422, replay.call(ALICE, 15).first
      status, document = replay.call(ALICE, 14)
      assert_equal 200, status
      frames = document.fetch("data").fetch("frames")
      assert_equal (finish - 14 * 86400).iso8601, frames.first.fetch("at")
      assert_equal finish.iso8601, frames.last.fetch("at")
      assert_equal ["100.0", 0, {}], frames.last.values_at("cash", "closed", "allocated")
    end
  end

  def test_position_watches_are_owner_scoped_and_survive_unfollowing_the_trader
    with_database do
      @notes.subscribe(ALICE, CODE, "Trader")
      observe([position(1)], T0)
      assert_empty @notes.position_watches(ALICE)
      assert_nil @notes.position_watch(BOB, CODE, "1", remove: false)
      2.times { assert @notes.position_watch(ALICE, CODE, "1", remove: false) }
      assert_equal ["1"], @notes.position_watches(ALICE).map { |row| row["sub_position_id"] }
      assert_empty @notes.position_watches(BOB)
      @notes.unsubscribe(ALICE, CODE)
      assert_includes @notes.subscribed_traders, CODE
      assert @notes.position_watch(ALICE, CODE, "1", remove: true)["removed"]
      assert_empty @notes.subscribed_traders
    end
  end

  def test_focus_route_resolves_the_owners_opening_after_prism_delivery
    with_database do
      @now = Time.now.utc
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], @now - 30)
      observe([position(7, opened_at: @now - 5)], @now)
      id = @notes.pending.first.fetch("id").to_i
      @notes.acknowledge([{ "id" => id, "outcome" => "sent" }])
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      path = "/v1/watch/openings/#{id}/focus"
      assert_equal 401, call(app, "PUT", path, token: "wrong").first
      assert_equal 409, call(app, "PUT", path, owner: BOB).first
      2.times do
        status, body = call(app, "PUT", path)
        assert_equal [200, "7", nil], [status, body.dig("data", "sub_position_id"), body.dig("data", "market")]
      end
      assert_equal 1, @notes.position_watches(ALICE).size
    end
  end

  def test_only_explicit_paper_acceptance_reserves_owner_scoped_margin
    with_database do
      @now = Time.now.utc
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], @now - 30)
      observe([position(7, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "100.0", leverage: "5.0", opened_at: @now - 6),
               position(8, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "100.0", leverage: "5.0", opened_at: @now - 5)], @now)
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      ids = @notes.pending.map { |item| item.fetch("id") }
      focus = ->(id, owner = ALICE) { call(app, "PUT", "/v1/watch/openings/#{id}/focus", owner: owner).last.fetch("data") }
      assert_equal "no_budget", focus.call(ids[0]).dig("plan", "verdict")
      assert_equal({ "budget" => nil, "active_positions" => [] }, call(app, "GET", "/v1/watch/budget").last.fetch("data"))
      accept = ->(id) { call(app, "PUT", "/v1/watch/openings/#{id}/accept").last.fetch("data") }
      assert_equal [false, "no_budget"], accept.call(ids[0]).then { |data| [data["accepted"], data.dig("plan", "verdict")] }
      assert_equal 422, call(app, "PUT", "/v1/watch/budget", body: { budget: "5" }.to_json).first
      assert_equal 422, call(app, "PUT", "/v1/watch/budget", body: { budget: "100", extra: 1 }.to_json).first
      assert_equal "1000.00", call(app, "PUT", "/v1/watch/budget", body: { budget: "1000.00" }.to_json).last.dig("data", "budget")
      first = focus.call(ids[0]).fetch("plan")
      assert_equal %w[go 75.47], first.values_at("verdict", "margin")
      assert_equal first, focus.call(ids[0]).fetch("plan"), "asking again must not count the same stake twice"
      second = focus.call(ids[1]).fetch("plan")
      assert_equal %w[go 75.47], second.values_at("verdict", "margin")
      budget = ->(owner = ALICE) { call(app, "GET", "/v1/watch/budget", owner: owner).last.fetch("data").fetch("active_positions") }
      assert_empty budget.call, "a preview is not an acceptance"
      assert_equal 404, call(app, "PUT", "/v1/watch/openings/#{ids[0]}/accept", owner: BOB).first
      assert_equal [true, first], accept.call(ids[0]).values_at("accepted", "plan")
      assert_equal first, accept.call(ids[0]).fetch("plan"), "a retry preserves the exact accepted plan"
      assert_equal [{ "instrument" => "ETH-USDT-SWAP", "side" => "long", "margin" => "75.47", "planned_loss" => first.fetch("planned_loss") }],
                   budget.call
      assert_equal [true, second], accept.call(ids[1]).values_at("accepted", "plan")
      assert_equal 2, budget.call.size, "different positions on the same instrument count separately"
      assert_empty budget.call(BOB)
      cancel_path = "/v1/watch/openings/#{ids[0]}/accept"
      assert_equal 404, call(app, "DELETE", cancel_path, owner: BOB).first
      2.times { assert_equal({ "cancelled" => true }, call(app, "DELETE", cancel_path).last.fetch("data")) }
      assert_equal 1, budget.call.size
      assert_equal 404, call(app, "PUT", cancel_path).first, "a replayed acceptance cannot restore released margin"
      assert_equal [ids.size - 1, true], [@notes.position_watches(ALICE).size, @notes.subscribed?(ALICE, CODE)]
    end
  end

  def test_paper_result_uses_observed_exit_side_and_frozen_costs
    with_database do
      plan = { "price" => "100", "notional" => "100", "side" => "long", "fee_bps_per_side" => 10, "slippage_bps_per_side" => 5 }
      row = { "quote_status" => "fresh", "bid" => "110", "ask" => "111", "exit_at" => Time.now.utc.iso8601 }
      assert_equal "9.685", @notes.send(:paper_result, row, plan)["net_usdt"]
      assert_equal "-11.3165", @notes.send(:paper_result, row, plan.merge("side" => "short"))["net_usdt"]
      assert_nil @notes.send(:paper_result, row.merge("quote_status" => "stale"), plan)
      assert_nil @notes.send(:paper_result, row.except("bid"), plan)
    end
  end

  def test_a_living_card_reads_its_opening_keeps_its_plan_and_its_close_names_the_opening
    with_database do
      @now = Time.now.utc - 120
      @notes.subscribe(ALICE, CODE, "Lead")
      @notes.subscribe(BOB, CODE, "Lead")
      @now += 120
      observe([], @now - 60)
      observe([position(7, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "100.0", leverage: "5.0", opened_at: @now - 56)], @now - 50)
      openings = @notes.pending.to_h { |item| [item.fetch("owner_ref"), item.fetch("id").to_i] }
      @notes.acknowledge(openings.values.map { |id| { "id" => id, "outcome" => "sent" } })
      opened_event = @store.with { |db| db.exec("SELECT id FROM trading_lab.lead_position_events WHERE kind = 'opened' AND sub_position_id = '7'").first.fetch("id") }
      @watch.record_quotes({ opened_event => ["ETH-USDT-SWAP", { "status" => "fresh", "last" => "100.2", "bid" => "100.1", "ask" => "100.3",
                                                                   "exchange_updated_at" => (@now - 49).iso8601(3), "fetched_at" => (@now - 49).iso8601(3) }] },
                           fallback_at: @now)
      ticker = TickerQuotes.new
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: ticker)
      call(app, "PUT", "/v1/watch/budget", body: { budget: "1000" }.to_json)
      first = call(app, "PUT", "/v1/watch/openings/#{openings[ALICE]}/accept").last.dig("data", "plan")
      assert_equal "go", first["verdict"]

      feed = call(app, "GET", "/v1/watch/paper-activity").last.dig("data", "items")
      assert_equal [[openings[ALICE].to_s, true]], feed.map { |item| item.values_at("opening_id", "accepted") }
      other = call(app, "GET", "/v1/watch/paper-activity", owner: BOB).last.dig("data", "items")
      assert_equal [[openings[BOB].to_s, false]], other.map { |item| item.values_at("opening_id", "accepted") }
      refute feed.first.key?("owner_ref")

      # The price moves and the budget changes: the plan the person acted on stays as it was.
      observe([position(7, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "104.0", leverage: "5.0", opened_at: @now - 56)], @now - 40)
      call(app, "PUT", "/v1/watch/budget", body: { budget: "5000" }.to_json)
      again = call(app, "PUT", "/v1/watch/openings/#{openings[ALICE]}/focus")
      assert_equal [200, first], [again.first, again.last.dig("data", "plan")], again.inspect

      status, body = call(app, "GET", "/v1/watch/openings/#{openings[ALICE]}")
      card = body.fetch("data")
      assert_equal [200, "open", "104.0", true, first], [status, card["status"], card["mark_price"], card["following"], card["plan"]]
      assert_equal %w[okx.market.tickers 102.5], card.fetch("quote").values_at("source", "last"), "the live price is the public ticker, not the trader's mark"
      assert_equal %w[ETH-USDT-SWAP], ticker.asked.uniq
      assert_equal [["opened", "100.3"]], card.fetch("timeline").map { |entry| entry.values_at("kind", "signal_price") },
                   "a long's price at the signal is the ask the lab kept right after the opening"
      assert_equal (@now - 56).utc.iso8601(3), card.dig("timeline", 0, "at"), "the opening is dated by the exchange"
      observe([position(7, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "104.0", leverage: "5.0", size: "2.5", opened_at: @now - 56)], @now - 35)
      resized = call(app, "GET", "/v1/watch/openings/#{openings[ALICE]}").last.dig("data", "timeline").last
      assert_equal %w[updated 2.5 1.0], resized.values_at("kind", "size", "previous_size")
      assert_equal 404, call(app, "GET", "/v1/watch/openings/#{openings[ALICE]}", owner: BOB).first, "another owner's opening is not found"
      bob = call(app, "GET", "/v1/watch/openings/#{openings[BOB]}", owner: BOB).last.fetch("data")
      assert_equal [false, nil], [bob["following"], bob["plan"]], "reading follows nothing"

      2.times { |index| observe([], @now - 30 + index) }
      assert @watch.confirm_close(CODE, { "sub_position_id" => "7", "closed_at" => (@now - 29).iso8601, "close_price" => "103" }, @now - 20)
      closes = Lab::PrismWatch.new(@store).pending(limit: 10, schema: 2).select { |row| row.dig("artifact", "artifact_kind") == Lab::PrismWatch::CLOSE_KIND }
      assert_equal({ ALICE => openings[ALICE], BOB => openings[BOB] }, closes.to_h { |row| [row.fetch("owner_ref"), row.fetch("opening_notification_id")] },
                   "each owner's close names the opening that owner was told about")
      refute_equal openings[ALICE], openings[BOB]
      asked = ticker.asked.size
      closed = call(app, "GET", "/v1/watch/openings/#{openings[ALICE]}").last.fetch("data")
      assert_equal %w[closed 103], closed.values_at("status", "close_price")
      assert_nil closed["quote"], "a closed position asks the exchange for nothing"
      assert_equal asked, ticker.asked.size
      assert_equal %w[opened updated disappeared closed], closed.fetch("timeline").map { |entry| entry.fetch("kind") }
      assert_equal ["103", closed.fetch("exchange_closed_at")], closed.fetch("timeline").last.values_at("close_price", "at")
      refute_nil closed["exchange_closed_at"]
      assert_empty call(app, "GET", "/v1/watch/budget").last.dig("data", "active_positions")
      assert_equal 200, call(app, "DELETE", "/v1/watch/openings/#{openings[ALICE]}/accept").first
      assert_equal first, call(app, "GET", "/v1/watch/openings/#{openings[ALICE]}").last.dig("data", "plan"),
                   "a cancellation after confirmed close is a no-op"
    end
  end

  def test_a_frozen_plan_is_answered_without_a_price_after_the_close_and_under_concurrent_acceptance
    with_database do
      @now = Time.now.utc
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], @now - 60)
      observe([position(7, instrument: "ETH-USDT-SWAP", open_price: "100.0", mark_price: "100.0", leverage: "5.0", opened_at: @now - 56)], @now - 50)
      id = @notes.pending.first.fetch("id").to_i
      @notes.set_budget(ALICE, "1000")
      opening = @notes.focus_opening(ALICE, id)

      # Two accept calls at once, from separate connections: one plan is frozen and both see it.
      urls = Array.new(2) { Lab::ResearchStore.new(URL) }
      plans = urls.map { |store| Thread.new { Notes.new(store).follow_plan(ALICE, opening, { "change_24h" => { "last" => "100.0" } }, accept: true) } }.map(&:value)
      assert_equal 1, plans.map { |plan| plan["margin"] }.uniq.size
      frozen = plans.first
      assert_equal "go", frozen["verdict"]

      # No market reading and no mark: a frozen plan does not need a price.
      assert_equal frozen, @notes.follow_plan(ALICE, opening.merge("mark_price" => nil), nil)

      # The trader closes: following and its frozen plan still answer; a new follow of a closed one does not.
      2.times { |index| observe([], @now - 30 + index) }
      assert @watch.confirm_close(CODE, { "sub_position_id" => "7", "closed_at" => (@now - 29).iso8601, "close_price" => "103" }, @now - 20)
      again = @notes.focus_opening(ALICE, id)
      refute_nil again, "the follower's own closed position is still answered"
      assert_equal frozen, @notes.follow_plan(ALICE, again, nil)
      @notes.subscribe(BOB, CODE, "Lead")
      assert_nil @notes.focus_opening(BOB, id), "another owner's opening is not answered"
    end
  end

  def test_a_trader_the_lab_has_barely_measured_is_not_followed_and_a_high_leverage_one_is_not_either
    with_database(trades: nil) do
      @now = Time.now.utc
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], @now - 30)
      observe([position(7, leverage: "5.0", opened_at: @now - 5), position(8, leverage: "100.0", opened_at: @now - 4)], @now)
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      call(app, "PUT", "/v1/watch/budget", body: { budget: "1000.00" }.to_json)
      ids = @notes.pending.map { |item| item.fetch("id") }
      plans = ids.map { |id| call(app, "PUT", "/v1/watch/openings/#{id}/focus").last.dig("data", "plan") }
      assert_equal [%w[blocked thin_record], %w[blocked leverage_too_high]], plans.map { |plan| plan.values_at("verdict", "reason") }
      Experience.trades = 25
      plans = ids.map { |id| call(app, "PUT", "/v1/watch/openings/#{id}/focus").last.dig("data", "plan") }
      assert_equal [["go", nil], %w[blocked leverage_too_high]], plans.map { |plan| plan.values_at("verdict", "reason") }
      accepted = call(app, "PUT", "/v1/watch/openings/#{ids[1]}/accept").last.fetch("data")
      assert_equal [false, "leverage_too_high"], [accepted["accepted"], accepted.dig("plan", "reason")]
    end
  end

  def test_an_unreadable_contract_does_not_starve_the_other_focused_contracts
    with_database do
      @now = Time.now.utc
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], @now - 30)
      observe([position(7, instrument: "AAA-USDT-SWAP", opened_at: @now - 6), position(8, instrument: "BBB-USDT-SWAP", opened_at: @now - 5)], @now)
      @notes.pending.each { |item| @notes.focus_opening(ALICE, item.fetch("id")) }
      seen = []
      context = Object.new
      context.define_singleton_method(:context) do |name|
        seen << name
        raise ArgumentError, "unreadable" if name == "AAA-USDT-SWAP"
        { "instrument" => name, "fetched_at" => Time.now.utc.iso8601(6) }
      end
      assert_raises(ArgumentError) { @notes.refresh_focus_market(context) }
      @notes.refresh_focus_market(context)
      assert_equal %w[AAA-USDT-SWAP BBB-USDT-SWAP], seen
      assert_equal "BBB-USDT-SWAP", @notes.focus_market("BBB-USDT-SWAP").fetch("instrument")
    end
  end

  def test_prism_delivers_a_confirmed_close_once_to_watchers_of_that_position
    with_database do
      now = @now = Time.now.utc
      other_watcher = "c" * 64
      [ALICE, BOB, other_watcher].each { |owner| @notes.subscribe(owner, CODE, "Trader") }
      observe([position(1, opened_at: now - 30), position(2, opened_at: now - 30)], now)
      [[ALICE, "1"], [BOB, "1"], [other_watcher, "2"]].each do |owner, id|
        assert @notes.position_watch(owner, CODE, id, remove: false)
      end
      [ALICE, other_watcher].each { |owner| @notes.unsubscribe(owner, CODE) }
      2.times { |index| observe([position(2, opened_at: now - 30)], now + index + 1) }
      feed = -> { Lab::PrismWatch.new(@store).pending(limit: 10, schema: 2) }
      assert_empty feed.call
      assert @watch.confirm_close(CODE, { "sub_position_id" => "1", "closed_at" => now.iso8601, "close_price" => "101" }, now + 3)
      rows = feed.call
      assert_equal [ALICE, BOB], rows.map { |row| row.fetch("owner_ref") }.sort
      assert rows.all? { |row| row.dig("artifact", "artifact_kind") == Lab::PrismWatch::CLOSE_KIND }
      assert @notes.position_watch(ALICE, CODE, "1", remove: true)["removed"]
      assert_equal [BOB], feed.call.map { |row| row.fetch("owner_ref") }
    end
  end

  def test_a_close_goes_only_to_owners_told_of_its_opening
    with_database do
      now = Time.now.utc
      late = "c" * 64
      midway = "d" * 64
      [ALICE, BOB].each { |owner| @notes.subscribe(owner, CODE, "Trader") }
      observe([], now - 60)
      @now = now - 10
      @notes.subscribe(midway, CODE, "Trader")
      observe([position(1, opened_at: now - 20)], now)
      openings = @store.with { |db| db.exec("SELECT id, owner_ref FROM trading_lab.lead_watch_notifications WHERE kind = 'opened'").to_a }
      assert_equal [ALICE, BOB, midway].sort, openings.map { |row| row.fetch("owner_ref") }.sort
      bob = openings.find { |row| row.fetch("owner_ref") == BOB }.fetch("id").to_i
      @notes.acknowledge([{ "id" => bob, "outcome" => "undeliverable" }], kinds: %w[opened])
      @notes.subscribe(late, CODE, "Trader")
      2.times { |index| observe([], now + index + 1) }
      assert @watch.confirm_close(CODE, { "sub_position_id" => "1", "closed_at" => now.iso8601, "close_price" => "101" }, now + 3)
      closes = @store.with { |db| db.exec("SELECT owner_ref FROM trading_lab.lead_watch_notifications WHERE kind = 'closed'").column_values(0) }
      # Bob's opening never reached him, the midway subscriber joined after OKX opened the trade and the
      # late one never heard of it: none of them gets the close.
      assert_equal [ALICE], closes
    end
  end

  def test_an_owner_cannot_hold_more_position_watches_than_subscriptions_and_a_known_one_stays_idempotent
    with_database do
      @notes.subscribe(ALICE, CODE, "Trader")
      positions = (1..Notes::MAX_SUBSCRIPTIONS_PER_OWNER + 1).map { |id| position(id) }
      observe(positions, T0)
      positions.first(Notes::MAX_SUBSCRIPTIONS_PER_OWNER).each { |item| assert @notes.position_watch(ALICE, CODE, item["sub_position_id"], remove: false) }
      error = assert_raises(Notes::Limit) { @notes.position_watch(ALICE, CODE, positions.last["sub_position_id"], remove: false) }
      assert_equal "position_watch_limit", error.message
      assert @notes.position_watch(ALICE, CODE, "1", remove: false), "a watch already held is not a new one"
      assert @notes.position_watch(ALICE, CODE, "1", remove: true)["removed"]
      assert @notes.position_watch(ALICE, CODE, positions.last["sub_position_id"], remove: false), "a freed place can be taken"
    end
  end

  def test_a_position_the_exchange_never_confirmed_closed_no_longer_holds_its_trader
    with_database do
      @notes.subscribe(ALICE, CODE, "Trader")
      observe([position(1)], T0)
      assert @notes.position_watch(ALICE, CODE, "1", remove: false)
      @notes.unsubscribe(ALICE, CODE)
      assert_equal [CODE], @notes.subscribed_traders
      @store.with { |db| db.exec_params("UPDATE trading_lab.lead_position_states SET status = 'close_unconfirmed', disappeared_at = now() WHERE unique_code = $1", [CODE]) }
      assert_empty @notes.subscribed_traders
    end
  end

  def test_a_trader_held_only_by_a_position_watch_counts_against_the_watch_capacity
    with_database do
      @notes.subscribe(ALICE, CODE, "Trader")
      observe([position(1)], T0)
      @notes.position_watch(ALICE, CODE, "1", remove: false)
      @notes.unsubscribe(ALICE, CODE)
      @store.with do |db|
        (Notes::MAX_SUBSCRIBED_TRADERS - 1).times do |index|
          db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, 'x', now())",
                         [format("%064x", index + 1), format("%016d", index + 1)])
        end
      end
      assert_equal "watch_capacity", assert_raises(Notes::Limit) { @notes.subscribe(BOB, OTHER, "Other") }.message
    end
  end

  def test_the_activity_route_is_private_validated_and_cached_per_trader_and_view
    with_database do
      calls = []
      okx = Object.new
      okx.define_singleton_method(:trader_activity) { |code, windows:| calls << [code, windows]; { "unique_code" => code, "windows" => windows ? {} : nil } }
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: okx)
      path = "/v1/watch/traders/#{CODE}/activity"
      assert_equal 401, call(app, "GET", path, token: "wrong").first
      assert_equal 422, call(app, "GET", path, query: "windows=2").first
      assert_equal 422, call(app, "GET", path, query: "x=1").first
      2.times { assert_equal [200, CODE], call(app, "GET", path).then { |status, body| [status, body.dig("data", "unique_code")] } }
      assert_equal [[CODE, true]], calls
      assert_nil call(app, "GET", path, query: "windows=0").last.dig("data", "windows")
      assert_equal [[CODE, true], [CODE, false]], calls
    end
  end

  def test_a_fresh_opening_reaches_its_subscribers_once_and_only_them
    with_database do
      assert_equal 0, @notes.subscribe(ALICE, CODE, "Fixed-Explorer-Auto")["hidden_positions"]
      @notes.subscribe(BOB, OTHER, "Agave")
      observe([position(1)], T0 - 60)
      observe([position(1), position(2, opened_at: T0 - 20)], T0)
      pending = @notes.pending
      assert_equal [[ALICE, "Fixed-Explorer-Auto", CODE, "2", "long", "BTC-USDT-SWAP"]],
                   pending.map { |item| item.values_at("owner_ref", "label", "unique_code", "sub_position_id", "side", "instrument") }
      assert_empty @notes.focused_traders
      assert_nil @notes.focus_opening(BOB, pending.first.fetch("id"))
      2.times { assert_equal "2", @notes.focus_opening(ALICE, pending.first.fetch("id")).fetch("sub_position_id") }
      assert_equal [CODE], @notes.focused_traders
      context = Object.new
      context.define_singleton_method(:context) { |name| { "instrument" => name, "fetched_at" => Time.now.utc.iso8601(6) } }
      @notes.refresh_focus_market(context)
      assert_equal "BTC-USDT-SWAP", @notes.focus_market("BTC-USDT-SWAP").fetch("instrument")
      context.define_singleton_method(:context) { |_| raise "fresh market should be reused" }
      @notes.refresh_focus_market(context)
      assert_nil @notes.recent_channel_signal("BTC-USDT-SWAP")
      assert_equal "20.000", pending.first["detection_lag_seconds"]
      assert_equal ["opened", true, {}], pending.first.values_at("kind", "subscribed", "payload")
      assert_equal 1, @notes.acknowledge([{ "id" => Integer(pending.first["id"], 10), "outcome" => "sent" }])
      assert_empty @notes.pending
      assert_equal 0, @notes.acknowledge([{ "id" => Integer(pending.first["id"], 10), "outcome" => "undeliverable" }]), "the first outcome stays"
    end
  end

  def test_stale_hidden_and_baseline_positions_are_recorded_but_never_queued
    with_database do
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([position(1)], T0 - 60)
      observe([position(1), position(2, opened_at: T0 - 3600), position(3, hidden: true, instrument: nil, opened_at: nil)], T0)
      assert_equal %w[2 3], @watch.events(kind: "opened").map { |item| item["sub_position_id"] }
      assert_empty @notes.pending
      @misses = nil
      observe([position(9)], T0, code: OTHER)
      assert_empty @notes.pending, "the first read of a newly subscribed trader is a baseline"
    end
  end

  def test_an_opening_found_after_a_blind_period_is_not_announced
    with_database do
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([position(1)], T0 - 3600)
      observe([position(1), position(2, opened_at: T0 - 10)], T0)
      assert_empty @notes.pending
    end
  end

  def test_unsubscribing_or_waiting_past_the_window_stops_delivery
    with_database do
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([position(1)], T0 - 60)
      observe([position(1), position(2)], T0)
      assert_equal 1, @notes.pending.size
      @now = T0 + Notes::DELIVERY_WINDOW_SECONDS + 1
      assert_empty @notes.pending, "too late to be worth telling"
      @now = T0
      assert @notes.unsubscribe(ALICE, CODE)
      assert_empty @notes.pending
      refute @notes.unsubscribe(ALICE, CODE)
    end
  end

  def test_subscribing_checks_the_trader_the_owner_and_the_limits
    okx = FakeOkx.new(OTHER => Lab::OkxLeadTraders::Error.new("OKX error 59269: This futures lead trader doesn't exist"),
                      "1761D578C7A15813" => { "positions" => [position(1, hidden: true)], "complete" => true })
    with_database(okx: okx) do
      assert_raises(Notes::Unobservable) { @notes.subscribe(ALICE, OTHER, "Gone") }
      assert_equal 1, @notes.subscribe(ALICE, "1761D578C7A15813", "Hidden one")["hidden_positions"]
      assert_raises(ArgumentError) { @notes.subscribe("not-hex", CODE, "x") }
      assert_raises(ArgumentError) { @notes.subscribe(ALICE, "../x", "x") }
      assert_raises(ArgumentError) { @notes.subscribe(ALICE, CODE, "") }
      assert_raises(ArgumentError) { @notes.subscribe(ALICE, CODE, "x" * 65) }
      @notes.subscribe(ALICE, CODE, "First")
      @notes.subscribe(ALICE, CODE, "Renamed")
      assert_equal %w[1761D578C7A15813 CEB867A1A00B6682], @notes.subscriptions(ALICE).map { |item| item["unique_code"] }.sort
      assert_equal "Renamed", @notes.subscriptions(ALICE).find { |item| item["unique_code"] == CODE }["label"]
      assert_empty @notes.subscriptions(BOB)

      18.times { |index| @notes.subscribe(ALICE, format("%016X", index + 1), "t#{index}") }
      limit = assert_raises(Notes::Limit) { @notes.subscribe(ALICE, format("%016X", 99), "one too many") }
      assert_equal "subscription_limit", limit.message
      @notes.subscribe(ALICE, CODE, "renaming an existing one is not a new subscription")

      @store.with do |db|
        30.times { |index| db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions VALUES ($1, $2, 'x', $3)", [BOB, format("%016X", 1000 + index), T0.iso8601]) }
      end
      capacity = assert_raises(Notes::Limit) { @notes.subscribe("c" * 64, format("%016X", 5000), "new trader") }
      assert_equal "watch_capacity", capacity.message
      @notes.subscribe("c" * 64, CODE, "an already watched trader still fits")
    end
  end

  def test_suggestions_reach_chosen_owners_without_a_subscription_and_only_once
    with_database do
      queue = lambda do |**options|
        @store.with do |db|
          Notes.queue(db, kind: "suggestion", unique_code: OTHER, dedupe_key: "suggestion:2026-11-28:#{OTHER}", at: T0,
                          payload: { "label" => "Agave", "pnl_ratio_change_1d" => "0.08" }, **options)
        end
      end
      assert_equal 2, queue.call(to: [ALICE, BOB])
      assert_equal 0, queue.call(to: [ALICE]), "the same suggestion is queued once per owner"
      rows = @notes.pending
      assert_equal [["suggestion", ALICE, "Agave", false], ["suggestion", BOB, "Agave", false]],
                   rows.map { |item| item.values_at("kind", "owner_ref", "label", "subscribed") }
      assert_equal({ "label" => "Agave", "pnl_ratio_change_1d" => "0.08" }, rows.first["payload"])
      @notes.subscribe(ALICE, OTHER, "Mine")
      assert_equal [true, "Mine"], @notes.pending.first.values_at("subscribed", "label"), "the owner's own label wins once subscribed"
      assert @notes.subscribed?(ALICE, OTHER)
      refute @notes.subscribed?(BOB, OTHER)
    end
  end

  def test_trader_news_is_handed_out_only_while_the_owner_follows_the_trader
    with_database do
      @notes.subscribe(ALICE, CODE, "Lead")
      @store.with do |db|
        assert_equal 1, Notes.queue(db, kind: "loss_streak", unique_code: CODE, dedupe_key: "loss_streak:#{CODE}:7", at: T0, to: :subscribers,
                                        payload: { "losses" => %w[-0.031 -0.012] })
      end
      assert_equal ["loss_streak"], @notes.pending.map { |item| item["kind"] }
      @notes.unsubscribe(ALICE, CODE)
      assert_empty @notes.pending
    end
  end

  def test_queueing_rejects_unknown_kinds_payloads_and_owners
    with_database do
      @store.with do |db|
        assert_raises(ArgumentError) { Notes.queue(db, kind: "rumour", unique_code: CODE, dedupe_key: "x", at: T0, to: [ALICE]) }
        assert_raises(ArgumentError) { Notes.queue(db, kind: "suggestion", unique_code: CODE, dedupe_key: "x", at: T0, to: [ALICE], payload: []) }
        assert_raises(ArgumentError) { Notes.queue(db, kind: "suggestion", unique_code: CODE, dedupe_key: "x", at: T0, to: ["nope"]) }
        assert_equal 0, Notes.queue(db, kind: "suggestion", unique_code: CODE, dedupe_key: "x", at: T0, to: [])
      end
    end
  end

  def summary_client(pnl, stats, code: "0")
    transport = lambda do |uri|
      rows = uri.path.end_with?("public-pnl") ? pnl : stats
      [200, JSON.generate("code" => code, "msg" => code == "0" ? "" : "This futures lead trader doesn't exist", "data" => rows)]
    end
    Lab::OkxLeadTraders.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil })
  end

  def test_the_trader_summary_reads_the_latest_90_day_record
    day = 86_400_000
    pnl = [{ "beginTs" => (1_795_795_200_000).to_s, "pnl" => "676717.6", "pnlRatio" => "5.5235" },
           { "beginTs" => (1_795_795_200_000 + day).to_s, "pnl" => "692347.6", "pnlRatio" => "5.6511" }]
    stats = [{ "winRatio" => "0.5238", "profitDays" => "22", "lossDays" => "20", "ccy" => "USDT" }]
    summary = summary_client(pnl, stats).trader_summary(CODE)
    assert_equal ["692347.6", "5.6511", "0.1276", "0.5238", 22, 20, 90], summary.values_at("pnl_90d", "pnl_ratio_90d", "pnl_ratio_change_1d",
                                                                                  "win_ratio_90d", "profit_days_90d", "loss_days_90d", "window_days")
    assert_equal "2026-11-28T16:00:00.000Z", summary["as_of"]
    assert_raises(Lab::OkxLeadTraders::Error) { summary_client(pnl, []).trader_summary(CODE) }
    assert_raises(ArgumentError) { summary_client(pnl, stats).trader_summary("../x") }
    error = assert_raises(Notes::Unobservable) { Notes.new(nil, okx: summary_client([], [], code: "59269")).summary(CODE) }
    assert_match(/59269/, error.message)
  end

  def test_acknowledgements_are_validated
    with_database do
      assert_raises(ArgumentError) { @notes.acknowledge([]) }
      assert_raises(ArgumentError) { @notes.acknowledge([{ "id" => 1, "outcome" => "read" }]) }
      assert_raises(ArgumentError) { @notes.acknowledge([{ "id" => "1", "outcome" => "sent" }]) }
      assert_raises(ArgumentError) { @notes.acknowledge([{ "id" => 7, "outcome" => "sent" }]) }
    end
  end

  def test_the_watcher_follows_subscribed_traders_after_its_configured_list
    with_database do
      @notes.subscribe(ALICE, OTHER, "Agave")
      seen = []
      okx = Object.new
      okx.define_singleton_method(:current_positions) { |code| seen << code; { "positions" => [], "complete" => true } }
      watcher = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, interval_seconds: 15,
                                     subscribed: -> { @notes.subscribed_traders }, clock: -> { T0 }, log: ->(_) {})
      watcher.cycle
      assert_equal [CODE, OTHER], seen
      logs = []
      broken = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, interval_seconds: 15,
                                    subscribed: -> { raise Lab::ResearchStore::Unavailable, "down" }, outstanding: -> { [OTHER] },
                                    clock: -> { T0 }, log: ->(line) { logs << line })
      assert_equal [CODE, OTHER], broken.targets
      assert(logs.any? { |line| line.include?("subscriptions unavailable") })
      many = Lab::LeadWatcher.new(leaders: [CODE], store: @watch, okx: okx, interval_seconds: 15,
                                  subscribed: -> { Array.new(60) { |index| format("%016X", index + 1) } }, clock: -> { T0 }, log: ->(line) { logs << line })
      assert_equal 51, many.targets.size
      assert_includes many.targets, format("%016X", 50)
    end
  end

  def call(app, method, path, body: "", owner: ALICE, query: "", token: "test-secret")
    env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query, "HTTP_AUTHORIZATION" => "Bearer #{token}",
            "rack.input" => StringIO.new(body) }
    env["HTTP_X_TRADING_WATCH_OWNER"] = owner if owner
    status, _, output = app.call(env)
    [status, JSON.parse(output.join)]
  end

  def test_prism_exports_only_pending_openings_and_journal_is_owner_bound
    with_database do
      now = Time.now.utc.floor(3)
      @notes.subscribe(ALICE, CODE, "Lead")
      observe([], now - 60)
      observe([position(2, opened_at: now - 20)], now)
      @store.with do |db|
        Notes.queue(db, kind: "suggestion", unique_code: OTHER, dedupe_key: "suggestion:1", at: now, to: [ALICE])
      end
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: @okx)
      feed = "/v1/watch/prism-notifications"
      journal = "/v1/watch/journal"
      assert_equal 401, call(app, "GET", feed, token: "wrong").first
      assert_equal 422, call(app, "GET", feed, query: "limit=0").first
      pending = call(app, "GET", feed).last.dig("data", "notifications")
      assert_equal 1, pending.size
      id, owner, artifact = pending.first.values_at("notification_id", "owner_ref", "artifact")
      assert_equal [ALICE, "trading-lab-lead-opening-#{id}", "trading.lead-opening"],
                   [owner, artifact["artifact_id"], artifact["artifact_kind"]]
      assert_equal ["OKX", "BTC-USDT-SWAP", "long", "20.000"], artifact.fetch("payload").values_at("venue", "instrument", "side", "detection_lag_seconds")
      refute_includes JSON.generate(artifact), ALICE
      @notes.subscribe(ALICE, CODE, "Renamed")
      assert_equal artifact, call(app, "GET", feed).last.dig("data", "notifications", 0, "artifact")

      path = "#{journal}/#{id}"
      decision = JSON.generate(decision: "skip", reason: "Price too far from invalidation")
      assert_equal 404, call(app, "PUT", path, body: decision, owner: BOB).first
      assert_equal 422, call(app, "PUT", path, body: decision, owner: nil).first
      status, first = call(app, "PUT", path, body: decision)
      assert_equal 200, status
      assert_equal [200, first], call(app, "PUT", path, body: decision)
      assert_equal 409, call(app, "PUT", path, body: JSON.generate(decision: "observe", reason: "Changed")).first
      assert_empty call(app, "GET", journal, owner: BOB).last.dig("data", "decisions")
      assert_equal [id.to_s, "skip", "BTC-USDT-SWAP"], call(app, "GET", journal).last.dig("data", "decisions", 0).values_at("notification_id", "decision", "instrument")

      @notes.acknowledge([{ "id" => id, "outcome" => "sent" }])
      assert_empty call(app, "GET", feed).last.dig("data", "notifications")
      assert_equal ["suggestion"], call(app, "GET", "/v1/watch/notifications").last.dig("data", "notifications").map { |note| note.fetch("kind") }
    end
  end

  def test_prism_targets_are_distinct_public_codes_without_a_credential
    with_database do
      @notes.subscribe(ALICE, CODE, "Lead")
      @notes.subscribe(BOB, CODE, "Same")
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: @okx)
      path = "/v1/watch/prism-targets"
      status, body = call(app, "GET", path, owner: nil, token: "wrong")
      assert_equal [200, ["757CC8A7D7FAC010", CODE]], [status, body.dig("data", "traders")]
      refute_includes JSON.generate(body), ALICE
    end
  end

  def test_recommendation_hide_is_shared_by_account_not_by_client
    with_database do
      writes = Lab::HTTPApp.new(token: "test-secret", store: @store)
      reads = Lab::HTTPApp.new(token: "test-secret", store: @store)
      path = "/v1/watch/recommendation-hides"
      assert_equal 401, call(writes, "PUT", "#{path}/#{CODE}", token: "wrong").first
      assert_equal 422, call(writes, "PUT", "#{path}/#{CODE}", owner: nil).first
      assert_equal [200, true], call(writes, "PUT", "#{path}/#{CODE}", body: JSON.generate(label: "Alice’s candidate")).then { |status, doc| [status, doc.dig("data", "hidden")] }
      assert_equal [CODE], call(reads, "GET", path).last.dig("data", "hidden_traders").map { |row| row["unique_code"] }
      assert_empty call(reads, "GET", path, owner: BOB).last.dig("data", "hidden_traders")
      assert_equal "Alice’s candidate", call(reads, "GET", path).last.dig("data", "hidden_traders", 0, "label")
      assert_equal 200, call(reads, "DELETE", "#{path}/#{CODE}", owner: BOB).first
      assert_equal [CODE], call(reads, "GET", path).last.dig("data", "hidden_traders").map { |row| row["unique_code"] }
      2.times do
        assert_equal [200, false], call(reads, "DELETE", "#{path}/#{CODE}").then { |status, doc| [status, doc.dig("data", "hidden")] }
      end
      assert_empty call(writes, "GET", path).last.dig("data", "hidden_traders")
      assert_empty @notes.subscriptions(ALICE)
    end
  end

  def test_recommendation_hide_expires_at_seven_days_and_retries_do_not_extend_it
    with_database do
      now = T0
      notes = Notes.new(@store, clock: -> { now })
      notes.hide_recommendation(ALICE, CODE)
      now = T0 + Notes::RECOMMENDATION_HIDE_SECONDS - 1
      notes.hide_recommendation(ALICE, CODE)
      assert_equal [CODE], notes.recommendation_hides(ALICE).map { |row| row["unique_code"] }
      assert_equal (T0 + Notes::RECOMMENDATION_HIDE_SECONDS).iso8601(3), notes.recommendation_hides(ALICE).first["hidden_until"]
      now += 1
      assert_empty notes.recommendation_hides(ALICE)
      notes.hide_recommendation(ALICE, CODE)
      assert_equal [CODE], notes.recommendation_hides(ALICE).map { |row| row["unique_code"] }
      assert_equal (now + Notes::RECOMMENDATION_HIDE_SECONDS).iso8601(3), notes.recommendation_hides(ALICE).first["hidden_until"]
    end
  end

  def test_recommendation_hides_are_capped_per_owner_and_expired_ones_are_deleted
    with_database do
      now = Time.now.utc.floor(3) # the HTTP app below reads the real clock
      notes = Notes.new(@store, clock: -> { now })
      codes = (1..Notes::MAX_RECOMMENDATION_HIDES_PER_OWNER).map { |index| format("%016X", index) }
      codes.each { |code| notes.hide_recommendation(ALICE, code) }
      error = assert_raises(Notes::Limit) { notes.hide_recommendation(ALICE, CODE) }
      assert_equal "recommendation_hide_limit", error.message
      notes.hide_recommendation(ALICE, codes.first)
      notes.hide_recommendation(BOB, CODE)
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      assert_equal [409, "recommendation_hide_limit"], call(app, "PUT", "/v1/watch/recommendation-hides/#{CODE}").then { |status, doc| [status, doc["error"]] }

      now += Notes::RECOMMENDATION_HIDE_SECONDS
      notes.hide_recommendation(ALICE, CODE)
      assert_equal [CODE], notes.recommendation_hides(ALICE).map { |row| row["unique_code"] }
      rows = @store.with { |db| db.exec_params("SELECT count(*) FROM trading_lab.recommendation_hides WHERE owner_ref = $1", [ALICE]).first["count"] }
      assert_equal "1", rows
    end
  end

  def test_http_view_for_subscriptions_notifications_and_acknowledgements
    okx = FakeOkx.new(OTHER => Lab::OkxLeadTraders::Error.new("OKX error 59269: This futures lead trader doesn't exist"))
    with_database(okx: okx) do
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: okx)
      status, body = call(app, "PUT", "/v1/watch/subscriptions/#{CODE}", body: JSON.generate(label: "Lead"))
      assert_equal [200, CODE, 0], [status, body.dig("data", "unique_code"), body.dig("data", "hidden_positions")]
      assert_equal [CODE], call(app, "GET", "/v1/watch/subscriptions").last.dig("data", "subscriptions").map { |item| item["unique_code"] }
      assert_equal [], call(app, "GET", "/v1/watch/subscriptions", owner: BOB).last.dig("data", "subscriptions")
      assert_equal [422, "trader_unobservable"], call(app, "PUT", "/v1/watch/subscriptions/#{OTHER}", body: JSON.generate(label: "x")).then { |s, b| [s, b["error"]] }
      assert_equal 422, call(app, "PUT", "/v1/watch/subscriptions/#{CODE}", body: JSON.generate(label: "x", extra: 1)).first
      assert_equal 422, call(app, "GET", "/v1/watch/subscriptions", owner: nil).first
      assert_equal 401, call(app, "GET", "/v1/watch/subscriptions", token: "wrong").first
      assert_equal 404, call(app, "PATCH", "/v1/watch/subscriptions/#{CODE}").first

      now = Time.now.utc
      @watch.observe(CODE, [position(1)], now - 60, complete: true, misses: {})
      @watch.observe(CODE, [position(1), position(2, opened_at: now - 20)], now, complete: true, misses: {})
      status, body = call(app, "GET", "/v1/watch/prism-notifications", owner: nil, query: "limit=10")
      notes = body.dig("data", "notifications")
      assert_equal [200, ["long"]], [status, notes.map { |item| item.dig("artifact", "payload", "side") }]
      assert_empty call(app, "GET", "/v1/watch/notifications", owner: nil).last.dig("data", "notifications")
      ack = JSON.generate(acks: [{ id: notes.first["notification_id"], outcome: "sent" }])
      assert_equal 422, call(app, "POST", "/v1/watch/notifications/acks", body: ack, owner: nil).first
      assert_equal [200, 1], call(app, "POST", "/v1/watch/prism-notifications/acks", body: ack, owner: nil).then { |s, b| [s, b.dig("data", "recorded")] }
      assert_equal [], call(app, "GET", "/v1/watch/notifications", owner: nil).last.dig("data", "notifications")
      assert_equal 422, call(app, "POST", "/v1/watch/notifications/acks", body: JSON.generate(acks: [{ id: 999, outcome: "sent" }]), owner: nil).first
      assert_equal 422, call(app, "GET", "/v1/watch/notifications", owner: nil, query: "limit=0").first

      assert_equal [200, true], call(app, "DELETE", "/v1/watch/subscriptions/#{CODE}").then { |s, b| [s, b.dig("data", "removed")] }
      summarising = Object.new
      summarising.define_singleton_method(:trader_summary) do |code|
        raise Lab::OkxLeadTraders::Error, "OKX error 59269: gone" if code == OTHER
        { "unique_code" => code, "pnl_ratio_90d" => "5.6511" }
      end
      summary_app = Lab::HTTPApp.new(token: "test-secret", store: @store, leaders: summarising)
      assert_equal [200, "5.6511"], call(summary_app, "GET", "/v1/watch/traders/#{CODE}/summary", owner: nil).then { |s, b| [s, b.dig("data", "pnl_ratio_90d")] }
      assert_equal [422, "trader_unobservable"], call(summary_app, "GET", "/v1/watch/traders/#{OTHER}/summary", owner: nil).then { |s, b| [s, b["error"]] }
      assert_equal 404, call(summary_app, "GET", "/v1/watch/traders/../summary", owner: nil).first
      assert_equal 503, call(Lab::HTTPApp.new(token: "test-secret", store: nil, leaders: okx), "GET", "/v1/watch/subscriptions").first
    end
  end
end
