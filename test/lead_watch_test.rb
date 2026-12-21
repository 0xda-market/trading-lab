# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "timeout"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The client and the planner need no database. The store, the watcher and the HTTP view run
# against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the
# trading_lab schema, so point it only at a disposable database).
class LeadWatchTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Store = Lab::LeadWatchStore
  CODE = "CEB867A1A00B6682"
  OTHER = "89CB0185A6F9BB72"
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 28, 12, 0, 0)

  # Shape of a real public-current-subpositions row, with overrides.
  def row(id, code: CODE, **overrides)
    { "ccy" => "USDT", "instId" => "BTC-USDT-SWAP", "instType" => "SWAP", "lever" => "20", "margin" => "616.639", "markPx" => "59340.1",
      "mgnMode" => "cross", "openAvgPx" => "61663.9", "openTime" => (T0.to_i * 1000 + id).to_s, "posSide" => "short", "subPos" => "100",
      "subPosId" => id.to_s, "uniqueCode" => code, "upl" => "2323.8", "uplRatio" => "3.76849339727134" }.merge(overrides.transform_keys(&:to_s))
  end

  # What OKX serves for a position whose details the trader keeps private.
  def hidden_row(id, code: CODE)
    row(id, code: code, instId: "", markPx: "", openAvgPx: "", openTime: "", subPos: "")
  end

  def client(data, code: "0", message: "")
    requests = []
    transport = lambda do |uri|
      requests << URI.decode_www_form(uri.query).to_h
      [200, JSON.generate("code" => code, "msg" => message, "data" => data)]
    end
    [Lab::OkxLeadTraders.new(transport: transport, clock: -> { 0.0 }, sleeper: ->(_) {}, throttle: { lock: Mutex.new, last_request_at: nil }), requests]
  end

  def position(id, **overrides)
    { "sub_position_id" => id.to_s, "hidden" => false, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "20.0",
      "open_price" => "100.0", "size" => "1.0", "margin" => "5.0", "mark_price" => "101.0", "unrealized_pnl" => "1.0",
      "opened_at_ms" => (T0.to_i * 1000) + id, "opened_at" => (T0 + (id / 1000.0)).iso8601(3) }.merge(overrides.transform_keys(&:to_s))
  end

  def test_only_position_subscribers_get_intermediate_polls
    time = 0
    reads = []
    watcher = Lab::LeadWatcher.new(leaders: [CODE, OTHER], store: nil, focused: -> { time < 40 ? [OTHER] : [] },
                                   monotonic: -> { time }, sleeper: ->(seconds) { time += seconds }, stop: -> { time > 60 })
    watcher.define_singleton_method(:poll) { |codes, _followed| reads << [time, codes] }
    watcher.run
    assert_equal [[0, [CODE, OTHER]], [15, [OTHER]], [30, [OTHER]], [60, [CODE, OTHER]]], reads
  end

  # --- OKX client -----------------------------------------------------------------------

  def test_reads_open_positions_oldest_first_with_exact_decimals
    api, requests = client([row(2), row(1, posSide: "net", subPos: "-3", lever: "3E+1")])
    read = api.current_positions(CODE)
    assert_equal({ "instType" => "SWAP", "uniqueCode" => CODE, "limit" => "100" }, requests.first)
    assert_equal true, read["complete"]
    assert_equal %w[1 2], read["positions"].map { |item| item["sub_position_id"] }
    first, second = read["positions"]
    assert_equal ["short", "30.0", "3.0", "61663.9", "59340.1", false], first.values_at("side", "leverage", "size", "open_price", "mark_price", "hidden")
    assert_equal ["BTC-USDT-SWAP", "short", "616.639", "2323.8"], second.values_at("instrument", "side", "margin", "unrealized_pnl")
    assert_equal "2026-11-28T12:00:00.001Z", first["opened_at"]
  end

  def test_keeps_rows_whose_details_okx_hides
    api, = client([hidden_row(7)])
    hidden = api.current_positions(CODE)["positions"].first
    assert_equal true, hidden["hidden"]
    assert_equal ["7", "short", "20.0", nil, nil, nil, nil], hidden.values_at("sub_position_id", "side", "leverage", "instrument", "open_price", "opened_at_ms", "size")
  end

  def test_a_full_page_is_not_complete
    api, = client((1..100).map { |id| row(id) })
    assert_equal false, api.current_positions(CODE)["complete"]
    assert_equal 100, api.current_positions(CODE)["positions"].size
  end

  def test_a_net_position_never_gets_a_guessed_side
    api, = client([row(1, posSide: "net", subPos: "-3"), row(2, posSide: "net", subPos: "4"), row(3, posSide: "net", subPos: ""),
                   row(4, posSide: "net", subPos: "0"), hidden_row(5).merge("posSide" => "net")])
    sides = api.current_positions(CODE)["positions"].to_h { |item| [item["sub_position_id"], item["side"]] }
    assert_equal({ "1" => "short", "2" => "long", "3" => nil, "4" => nil, "5" => nil }, sides)
  end

  def test_rejects_untrusted_rows_and_arguments
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1, code: OTHER)]).first.current_positions(CODE) }
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1), row(1)]).first.current_positions(CODE) }
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1, instId: "btc usdt")]).first.current_positions(CODE) }
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1, posSide: "flat")]).first.current_positions(CODE) }
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1, openAvgPx: "abc")]).first.current_positions(CODE) }
    assert_raises(Lab::OkxLeadTraders::Error) { client([row(1, subPosId: "x")]).first.current_positions(CODE) }
    assert_raises(ArgumentError) { client([]).first.current_positions("../x") }
    error = assert_raises(Lab::OkxLeadTraders::Error) { client([], code: "59269", message: "This futures lead trader doesn't exist").first.current_positions(CODE) }
    assert_match(/59269/, error.message)
  end

  # --- planner --------------------------------------------------------------------------

  def plan(positions, open: [], ever: nil, first: false, complete: true, misses: {}, known: {}, confirm: 2)
    Store.plan(positions: positions, open_ids: open, ever_ids: ever || open, first_sight: first, complete: complete, misses: misses, known: known,
                                                                                                                                       confirm: confirm)
  end

  def test_the_first_read_of_a_trader_is_a_baseline_not_an_opening
    events, = plan([position(1), position(2)], first: true)
    assert_equal %w[baseline baseline], events.map(&:first)
  end

  def test_a_new_id_after_the_baseline_is_an_opening_and_a_known_one_is_silent
    events, = plan([position(1), position(2)], open: %w[1])
    assert_equal [["opened", "2"]], events.map { |kind, item| [kind, item["sub_position_id"]] }
  end

  def test_a_position_must_stay_missing_before_it_counts_as_disappeared
    events, misses = plan([], open: %w[1])
    assert_empty events
    assert_equal({ "1" => 1 }, misses)
    events, misses = plan([], open: %w[1], misses: misses)
    assert_equal [["disappeared", "1"]], events.map { |kind, item| [kind, item["sub_position_id"]] }
    assert_empty misses
  end

  def test_a_reappearing_position_resets_its_count_and_a_gone_one_is_seen_not_reopened
    _, misses = plan([], open: %w[1])
    events, misses = plan([position(1)], open: %w[1], misses: misses)
    assert_empty events
    assert_empty misses
    events, = plan([position(1)], open: [], ever: %w[1])
    assert_equal ["seen"], events.map(&:first)
  end

  def test_an_incomplete_read_never_counts_toward_a_close
    events, misses = plan([], open: %w[1], complete: false)
    assert_empty events
    assert_empty misses
  end

  def test_a_known_position_whose_size_changed_is_updated_and_one_whose_details_appear_is_revealed
    known = { "1" => { "hidden" => "f", "size" => "1.0" }, "2" => { "hidden" => "t", "size" => nil }, "3" => { "hidden" => "f", "size" => "2" } }
    events, = plan([position(1, size: "0.5"), position(2), position(3, size: "2.000")], open: %w[1 2 3], known: known)
    assert_equal [["updated", "1", "1.0"], ["revealed", "2", nil]], events.map { |kind, item| [kind, item["sub_position_id"], item["previous_size"]] }
  end

  def test_a_size_okx_hides_is_unknown_not_a_change
    hidden = position(1, "hidden" => true, "instrument" => nil, "size" => nil)
    events, = plan([hidden], open: %w[1], known: { "1" => { "hidden" => "f", "size" => "1.0" } })
    assert_empty events
    events, = plan([position(1)], open: %w[1], known: { "1" => { "hidden" => "f", "size" => nil } })
    assert_empty events
  end

  # --- store, watcher and HTTP view (real database) -------------------------------------

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @watch = Store.new(@store)
    yield
  end

  def test_entry_context_is_forward_only_bounded_and_append_only
    require_relative "../lib/zero_x_da/trading_lab/lead_entry_context"
    with_database do
      observe([position(1)], T0) # baseline
      old = observe([position(1), position(2)], T0 + 1).first
      fresh = observe([position(1), position(2), position(3)], T0 + 200).first
      now = T0 + 205
      quote_calls = []
      context_calls = []
      quotes = Object.new
      quotes.define_singleton_method(:quotes) do |names, refresh:|
        quote_calls << [names, refresh]
        names.to_h { |name| [name, { "status" => "fresh", "bid" => "99", "ask" => "100", "fetched_at" => now.iso8601 }] }
      end
      market = Object.new
      market.define_singleton_method(:context) do |name|
        context_calls << name
        { "instrument" => name, "status" => "partial", "funding" => nil,
          "unavailable" => { "funding" => "upstream_rate_limited" }, "fetched_at" => now.iso8601 }
      end
      collector = Lab::LeadEntryContext.new(@store, market: market, quotes: quotes, clock: -> { now })
      assert_equal 1, collector.collect
      assert_equal 0, collector.collect
      assert_equal [[["BTC-USDT-SWAP"], true]], quote_calls
      assert_equal ["BTC-USDT-SWAP"], context_calls
      @store.with do |db|
        records = db.exec("SELECT * FROM trading_lab.lead_entry_contexts").to_a
        assert_equal [fresh.fetch("id").to_s], records.map { |r| r.fetch("event_id") }
        refute_equal old.fetch("id").to_s, records.first.fetch("event_id")
        assert_equal "100", JSON.parse(records.first.fetch("quote")).fetch("ask")
        assert_equal "partial", JSON.parse(records.first.fetch("market_context")).fetch("status")
        assert_equal now, Time.parse(records.first.fetch("collected_at"))
      end
      assert_raises(Lab::ResearchStore::Unavailable) do
        @store.with { |db| db.exec("DELETE FROM trading_lab.lead_entry_contexts") }
      end
    end
  end

  def test_entry_context_limits_instrument_requests_and_shares_one_snapshot_per_pass
    require_relative "../lib/zero_x_da/trading_lab/lead_entry_context"
    with_database do
      observe([], T0)
      instruments = %w[BTC BTC ETH SOL XRP ADA].map { |coin| "#{coin}-USDT-SWAP" }
      observe(instruments.each_with_index.map { |name, index| position(index + 1, instrument: name) }, T0 + 1)
      quote_calls = []
      calls = []
      quotes = Object.new
      quotes.define_singleton_method(:quotes) do |names, refresh:|
        quote_calls << names
        names.to_h { |name| [name, { "status" => "fresh" }] }
      end
      market = Object.new
      market.define_singleton_method(:context) do |name|
        calls << name
        { "instrument" => name, "status" => "ok" }
      end
      collector = Lab::LeadEntryContext.new(@store, market: market, quotes: quotes, clock: -> { T0 + 2 })
      assert_equal 5, collector.collect
      assert_equal 1, collector.collect
      assert_equal 0, collector.collect
      assert_equal [instruments.uniq.first(4), [instruments.last]], quote_calls
      assert_equal instruments.uniq, calls
    end
  end

  def test_prism_opening_is_eligible_but_capture_completing_after_window_is_not
    require_relative "../lib/zero_x_da/trading_lab/prism_position_feed"
    require_relative "../lib/zero_x_da/trading_lab/lead_entry_context"
    with_database do
      body = { "venue" => "OKX", "trader" => CODE, "position_id" => "1", "instrument" => "BTC-USDT-SWAP",
               "observed_at" => (T0 + 2).iso8601, "previous_complete_at" => T0.iso8601,
               "opened_at_ms" => (T0.to_i + 1) * 1000, "side" => "long", "size" => "1", "open_price" => "100" }
      event = { "seq" => 1, "subject" => "okx/#{CODE}/1", "event" => "issued", "body" => body }
      Lab::PrismPositionFeed.new(@store).consume(0, { "next_after" => 1, "events" => [event], "more" => false })
      now = T0 + 3
      quotes = Object.new
      quotes.define_singleton_method(:quotes) do |names, refresh:|
        names.to_h { |name| [name, { "status" => "unavailable", "reason" => "upstream_rate_limited" }] }
      end
      market = Object.new
      market.define_singleton_method(:context) do |name|
        now = T0 + 123
        { "instrument" => name, "status" => "ok" }
      end
      collector = Lab::LeadEntryContext.new(@store, market: market, quotes: quotes, clock: -> { now })
      assert_equal 0, collector.collect
      assert_equal 0, @store.with { |db| db.exec("SELECT count(*) FROM trading_lab.lead_entry_contexts").first.fetch("count").to_i }
      # Re-run before deadline with a partial quote; the projected opening is captured.
      now = T0 + 4
      market.define_singleton_method(:context) { |name| { "instrument" => name, "status" => "ok" } }
      assert_equal 1, collector.collect
      assert_equal "unavailable", @store.with { |db| db.exec("SELECT quote->>'status' AS status FROM trading_lab.lead_entry_contexts").first.fetch("status") }
    end
  end

  def test_prism_page_commits_open_and_close_once_with_the_cursor
    require_relative "../lib/zero_x_da/trading_lab/prism_position_feed"
    with_database do
      @store.with do |db|
        db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions VALUES ($1,$2,'test',$3)", ["a" * 64, CODE, T0.iso8601])
      end
      reader = Lab::PrismPositionFeed.new(@store)
      body = {"venue" => "OKX", "trader" => CODE, "position_id" => "1", "instrument" => "BTC-USDT-SWAP",
              "observed_at" => (T0 + 2).iso8601, "previous_complete_at" => T0.iso8601, "opened_at_ms" => (T0.to_i + 1) * 1000,
              "side" => "long", "size" => "1", "open_price" => "100"}
      event = {"seq" => 1, "subject" => "okx/#{CODE}/1", "event" => "issued", "body" => body}
      closed = event.merge("seq" => 2, "event" => "resolved", "body" => body.merge("closed_at_ms" => (T0.to_i + 5) * 1000,
                           "close_price" => "101", "observed_at" => (T0 + 6).iso8601))
      page = {"next_after" => 2, "more" => false, "events" => [event, closed]}
      assert_raises(ArgumentError) { reader.consume(0, page.merge("events" => [event, event])) }
      assert_empty @watch.events
      2.times { reader.consume(0, page) }
      assert_equal %w[opened closed], @watch.events.map { |e| e.fetch("kind") }
      replay = @watch.replay_frames(CODE, "100", T0, T0 + 86400)
      last = replay.fetch("frames").last
      assert_equal ["100.09", 1, 0], last.values_at("leader_balance", "leader_closed", "leader_skipped")
      assert_equal ["100.0", 0, 1], last.values_at("cash", "closed", "skipped")
      assert_equal({ "no_entry_quote" => 1 }, last.fetch("skipped_reasons"))
      assert_equal ["100.09", "100.0"], replay.fetch("curve").last.values_at("leader_balance", "follower_balance")
      @store.with do |db|
        assert_equal %w[opened closed], db.exec("SELECT kind FROM trading_lab.lead_watch_notifications ORDER BY id").column_values(0)
      end
    end
  end

  def test_prism_feed_retries_an_unreachable_hub_unless_run_once
    require_relative "../lib/zero_x_da/trading_lab/prism_position_feed"
    with_database do
      reader = Lab::PrismPositionFeed.new(@store)
      assert_raises(SystemCallError) { reader.run(url: "http://127.0.0.1:1/feed", once: true, stop: -> { false }) }
      calls = 0
      reader.run(url: "http://127.0.0.1:1/feed", once: false, pause: 0, stop: -> { (calls += 1) > 2 })
      assert_operator calls, :>, 2
    end
  end

  def observe(positions, at, code: CODE, complete: true, misses: @misses ||= {})
    @watch.observe(code, positions, at, complete: complete, misses: misses)
  end

  def test_cursor_cannot_advance_past_an_uncommitted_event_for_another_trader
    with_database do
      inserted = Queue.new
      release = Queue.new
      # Pause the first real observation after sequence allocation, before commit.
      @watch.define_singleton_method(:insert) do |db, values|
        id = super(db, values)
        inserted << db.backend_pid
        release.pop
        id
      end
      other = @store.independent_connection
      reader = @store.independent_connection
      second = nil
      second_pid = other.with(&:backend_pid)
      begin
        first = Thread.new { observe([position(1)], T0 + 1) }
        Timeout.timeout(5) do
          first_pid = inserted.pop
          second = Thread.new { Store.new(other).observe(OTHER, [position(2)], T0 + 2, complete: true, misses: {}) }
          reader.with do |db|
            until db.exec_params("SELECT $1::int = ANY(pg_blocking_pids($2::int)) AS blocked", [first_pid, second_pid]).first["blocked"] == "t"
              flunk "later event committed before the first" unless second.alive?
              sleep 0.01
            end
          end
          assert_empty Store.new(reader).events
        end
      ensure
        release.close
        first&.value
        second&.value
      end
      page = @watch.events(limit: 1)
      assert_equal [CODE], page.map { |event| event["unique_code"] }
      assert_equal [OTHER], @watch.events(after: page.first.fetch("id").to_i).map { |event| event["unique_code"] }
    end
  end

  def test_records_a_baseline_then_an_opening_with_its_lag_then_a_confirmed_close
    with_database do
      baseline = observe([position(1)], T0 + 10)
      assert_equal %w[baseline], baseline.map { |event| event["kind"] }
      assert_empty observe([position(1)], T0 + 20)

      opened = observe([position(1), position(2, instrument: "ETH-USDT-SWAP", opened_at: (T0 + 25).iso8601(3), opened_at_ms: (T0 + 25).to_i * 1000)], T0 + 33.5)
      assert_equal %w[opened], opened.map { |event| event["kind"] }
      assert_empty observe([position(2)], T0 + 40), "one missing read is not a close"
      gone = observe([position(2)], T0 + 50)
      assert_equal %w[disappeared], gone.map { |event| event["kind"] }

      rows = @watch.events
      assert_equal %w[baseline opened disappeared], rows.map { |item| item["kind"] }
      assert_equal rows.map { |item| Integer(item["id"], 10) }.sort, rows.map { |item| Integer(item["id"], 10) }
      assert_equal "8.500", rows[1]["detection_lag_seconds"]
      assert_equal ["1", "BTC-USDT-SWAP", "long", "20", "f"], [rows[2]["sub_position_id"], rows[2]["instrument"], rows[2]["side"], rows[2]["leverage"].sub(/\.0+\z/, ""), rows[2]["hidden"]]
      assert_nil rows[2]["mark_price"]
    end
  end

  def test_a_trader_with_nothing_open_at_first_read_still_gets_openings_afterwards
    with_database do
      assert_empty observe([], T0, code: OTHER, misses: {})
      opened = observe([position(5)], T0 + 60, code: OTHER, misses: {})
      assert_equal %w[opened], opened.map { |event| event["kind"] }
    end
  end

  def test_a_gone_position_that_reappears_is_recorded_as_seen_and_never_alerted_again
    with_database do
      observe([position(1)], T0)
      2.times { |index| observe([], T0 + 10 + index) }
      assert_equal %w[disappeared], @watch.events.last(1).map { |item| item["kind"] }
      again = observe([position(1)], T0 + 30)
      assert_equal %w[seen], again.map { |event| event["kind"] }
      assert_equal %w[baseline disappeared seen], @watch.events.map { |item| item["kind"] }
    end
  end

  def test_hidden_rows_are_recorded_without_inventing_details
    with_database do
      observe([], T0)
      hidden = position(9, "hidden" => true, "instrument" => nil, "open_price" => nil, "size" => nil, "opened_at" => nil, "opened_at_ms" => nil)
      event = observe([hidden], T0 + 5).first
      assert_equal "opened", event["kind"]
      stored = @watch.events.last
      assert_equal "t", stored["hidden"]
      assert_nil stored["instrument"]
      assert_nil stored["detection_lag_seconds"]
      lag = @watch.lag.find { |item| item["unique_code"].nil? }
      assert_equal %w[0 1 0], [lag["measured"], lag["unmeasured"], lag["clock_anomalies"]]
    end
  end

  def test_events_are_a_cursor_and_the_lag_summary_is_exact
    with_database do
      observe([], T0)
      observe([position(1, opened_at: (T0 + 100).iso8601(3)), position(2, opened_at: (T0 + 200).iso8601(3)), position(3, opened_at: (T0 + 300).iso8601(3))],
              T0 + 320)
      rows = @watch.events(kind: "opened")
      assert_equal %w[220.000 120.000 20.000], rows.map { |item| item["detection_lag_seconds"] }
      assert_equal rows.first(1), @watch.events(kind: "opened", limit: 1)
      assert_equal rows.drop(1), @watch.events(kind: "opened", after: Integer(rows.first["id"], 10))
      assert_equal [], @watch.events(unique_code: OTHER)
      total = @watch.lag.find { |item| item["unique_code"].nil? }
      assert_equal ["3", "20.000", "120.000", "200.000", "220.000"], total.values_at("measured", "min_seconds", "median_seconds", "p90_seconds", "max_seconds")
      assert_raises(ArgumentError) { @watch.events(limit: 0) }
      assert_raises(ArgumentError) { @watch.events(kind: "bogus") }
    end
  end

  def states(code: CODE)
    @watch.positions(unique_code: code, now: T0 + 3600).to_h { |item| [item["sub_position_id"], item] }
  end

  def test_the_latest_confirmed_state_follows_each_read_and_records_size_changes
    with_database do
      observe([position(1)], T0)
      state = states.fetch("1")
      assert_equal ["open", "1.0", "101.0", "f"], state.values_at("status", "size", "mark_price", "hidden")
      assert_equal state["first_seen_at"], state["last_seen_at"]

      assert_empty observe([position(1, mark_price: "105.5", unrealized_pnl: "5.5")], T0 + 60), "a new mark is state, not an event"
      state = states.fetch("1")
      assert_equal %w[105.5 5.5], state.values_at("mark_price", "unrealized_pnl")
      assert_equal (T0 + 60).strftime("%Y-%m-%d %H:%M:%S"), state["last_seen_at"][0, 19]
      assert_equal T0.strftime("%Y-%m-%d %H:%M:%S"), state["changed_at"][0, 19], "nothing changed but the mark"

      updated = observe([position(1, size: "0.4", margin: "2.0")], T0 + 120)
      assert_equal [["updated", "1.0", "0.4"]], updated.map { |event| event.values_at("kind", "previous_size", "size") }
      state = states.fetch("1")
      assert_equal ["0.4", "2.0"], state.values_at("size", "margin")
      assert_equal (T0 + 120).strftime("%Y-%m-%d %H:%M:%S"), state["changed_at"][0, 19]
      event = @watch.events(kind: "updated").first
      assert_equal ["1", "0.4"], [event["previous_size"].sub(/\.0+\z/, ""), event["size"]]
      assert_equal event["id"], state["last_event_id"]
      assert_empty observe([position(1, size: "0.4")], T0 + 180), "the same size again is no change"
    end
  end

  def test_a_hidden_position_whose_details_appear_is_revealed_and_hidden_details_keep_their_last_value
    with_database do
      observe([], T0)
      hidden = ->(id) { position(id, "hidden" => true, "instrument" => nil, "open_price" => nil, "size" => nil, "mark_price" => nil, "opened_at" => nil, "opened_at_ms" => nil) }
      observe([hidden.call(4)], T0 + 5)
      state = states.fetch("4")
      assert_equal ["t", nil, nil, nil], state.values_at("hidden", "instrument", "size", "details_seen_at")

      revealed = observe([position(4, instrument: "ETH-USDT-SWAP")], T0 + 65)
      assert_equal %w[revealed], revealed.map { |event| event["kind"] }
      state = states.fetch("4")
      assert_equal ["f", "ETH-USDT-SWAP", "1.0", "100.0"], state.values_at("hidden", "instrument", "size", "open_price")
      assert_equal (T0 + 65).strftime("%Y-%m-%d %H:%M:%S"), state["details_seen_at"][0, 19]

      assert_empty observe([hidden.call(4)], T0 + 125), "hiding again is no event"
      state = states.fetch("4")
      assert_equal ["t", "ETH-USDT-SWAP", "1.0", nil], state.values_at("hidden", "instrument", "size", "mark_price")
      assert_equal (T0 + 65).strftime("%Y-%m-%d %H:%M:%S"), state["details_seen_at"][0, 19], "details were last visible then"
      assert_equal (T0 + 125).strftime("%Y-%m-%d %H:%M:%S"), state["last_seen_at"][0, 19]
    end
  end

  def test_a_gone_position_is_close_pending_with_its_last_state_and_open_again_if_it_returns
    with_database do
      observe([position(1), position(2)], T0)
      observe([position(2)], T0 + 60)
      assert_equal "open", states.fetch("1")["status"], "one missing read is not a disappearance"
      observe([position(2)], T0 + 120)
      gone = states.fetch("1")
      assert_equal ["close_pending", "1.0", "101.0"], gone.values_at("status", "size", "mark_price")
      assert_equal (T0 + 120).strftime("%Y-%m-%d %H:%M:%S"), gone["disappeared_at"][0, 19]
      assert_equal T0.strftime("%Y-%m-%d %H:%M:%S"), gone["last_seen_at"][0, 19]
      assert_equal %w[1], @watch.positions(status: "close_pending").map { |item| item["sub_position_id"] }
      assert_equal "3600.000", gone["last_seen_age_seconds"]

      observe([position(1), position(2)], T0 + 180)
      back = states.fetch("1")
      assert_equal ["open", nil], back.values_at("status", "disappeared_at")
      assert_raises(ArgumentError) { @watch.positions(status: "gone") }
      assert_raises(ArgumentError) { @watch.positions(limit: 201) }
    end
  end

  def test_positions_recorded_before_the_state_table_get_their_state_from_the_latest_event
    with_database do
      observe([position(1), position(2)], T0)
      2.times { |index| observe([position(2)], T0 + 60 * (index + 1)) }
      @store.with do |db|
        db.exec("DELETE FROM trading_lab.lead_position_states")
        db.exec(File.read(File.expand_path("../db/migrate/007_lead_position_states.sql", __dir__), encoding: "UTF-8").split("-- Positions recorded before").last.sub(/\A[^\n]*\n/, ""))
      end
      assert_equal({ "1" => "close_pending", "2" => "open" }, states.transform_values { |item| item["status"] })
    end
  end

  class ScriptedOkx
    attr_reader :calls

    def initialize(script)
      @script = script
      @calls = []
    end

    def current_positions(code)
      @calls << code
      step = @script.fetch(code).shift
      raise step if step.is_a?(Exception)
      step
    end
  end

  def watcher(script, log, clock)
    Lab::LeadWatcher.new(leaders: script.keys, store: @watch, okx: ScriptedOkx.new(script), interval_seconds: 15,
                         clock: -> { clock.shift }, sleeper: ->(_) {}, log: ->(line) { log << line })
  end

  def test_the_watcher_keeps_going_past_a_failing_trader_and_never_mistakes_an_outage_for_a_close
    with_database do
      outage = Lab::OkxLeadTraders::Error.new("OKX responded with HTTP 502")
      ok = ->(*items) { { "positions" => items, "complete" => true } }
      script = {
        CODE => [ok.call(position(1)), outage, outage, ok.call(position(1), position(2))],
        OTHER => [outage, ok.call, ok.call, ok.call(position(3))]
      }
      log = []
      clock = (0..20).map { |step| T0 + step * 60 }
      lab = watcher(script, log, clock)
      4.times { lab.cycle }
      assert_equal 1, @watch.events(unique_code: CODE, kind: "baseline").size
      assert_equal %w[2], @watch.events(unique_code: CODE, kind: "opened").map { |item| item["sub_position_id"] }
      assert_empty @watch.events(unique_code: CODE, kind: "disappeared"), "two failed reads must not make the position disappear"
      assert_equal %w[3], @watch.events(unique_code: OTHER, kind: "opened").map { |item| item["sub_position_id"] }
      assert_equal 2, log.count { |line| line.include?("HTTP 502") && line.include?(CODE) }
      assert(log.any? { |line| line.start_with?("lead watcher: OPENED #{CODE} BTC-USDT-SWAP") })
      status = @watch.status(now: T0 + 3600).to_h { |item| [item["unique_code"], item] }
      assert_equal "ok", status.fetch(CODE)["last_outcome"]
      assert_equal "ok", status.fetch(OTHER)["last_outcome"]
    end
  end

  def test_a_trader_with_a_full_page_is_skipped_and_recorded_as_nothing
    with_database do
      full = { "positions" => (1..100).map { |id| position(id) }, "complete" => false }
      log = []
      watcher({ CODE => [full, full] }, log, (0..5).map { |step| T0 + step }).tap { |lab| 2.times { lab.cycle } }
      assert_empty @watch.events
      assert_equal 2, log.count { |line| line.include?("full page") && line.include?(CODE) }
    end
  end

  def test_pinned_traders_come_from_the_database_and_lead_the_target_list
    require_relative "../lib/zero_x_da/trading_lab/research_targets"
    with_database do
      seed = "757CC8A7D7FAC010"
      @store.with do |db|
        db.exec_params("INSERT INTO trading_lab.lead_watch_pinned (unique_code, created_at) VALUES ($1, now() + interval '1 second')", [OTHER])
        db.exec_params("INSERT INTO trading_lab.lead_watch_subscriptions VALUES ($1,$2,'test',$3)", ["a" * 64, CODE, T0.iso8601])
      end
      targets = Lab::ResearchTargets.new(@store, screened: -> { [CODE, "nonsense"] }, outstanding: -> { [OTHER] })
      assert_equal [seed, OTHER], targets.pinned
      assert_equal [seed, OTHER, CODE], targets.all
      watcher = Lab::LeadWatcher.new(leaders: [], pinned: -> { targets.pinned }, store: Lab::LeadWatchStore.new(@store))
      assert_equal [seed, OTHER], watcher.targets([])
      assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: [], store: Lab::LeadWatchStore.new(@store)) }
    end
  end

  def test_watcher_arguments_are_checked
    store = Object.new
    assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: [], store: store) }
    assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: [CODE, CODE], store: store) }
    assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: ["../x"], store: store) }
    assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: [CODE], store: store, interval_seconds: 5) }
    assert_raises(ArgumentError) { Lab::LeadWatcher.new(leaders: Array.new(51) { |index| format("%016X", index + 1) }, store: store) }
  end

  def test_an_unknown_side_is_stored_as_unknown
    with_database do
      observe([], T0)
      observe([position(1, side: nil)], T0 + 5)
      assert_nil @watch.events.last["side"]
    end
  end

  def test_a_future_exchange_time_is_a_clock_anomaly_kept_out_of_the_lag_statistics
    with_database do
      observe([], T0)
      observe([position(1, opened_at: (T0 + 200).iso8601(3)), position(2, opened_at: (T0 + 50).iso8601(3))], T0 + 60)
      rows = @watch.events(kind: "opened")
      assert_equal %w[-140.000 10.000], rows.map { |item| item["detection_lag_seconds"] }
      total = @watch.lag.find { |item| item["unique_code"].nil? }
      assert_equal ["1", "1", "10.000", "10.000", "10.000"], total.values_at("measured", "clock_anomalies", "min_seconds", "median_seconds", "max_seconds")
    end
  end

  def test_every_event_carries_the_traders_previous_complete_read_so_a_stale_discovery_is_visible
    with_database do
      observe([position(1)], T0)
      observe([position(1), position(2)], T0 + 30)
      observe([position(1), position(2), position(3)], T0 + 30 + 3 * 3600)
      rows = @watch.events
      assert_equal [nil, T0 + 0, T0 + 30].map { |time| time && time.utc.strftime("%Y-%m-%d %H:%M:%S") }, rows.map { |item| item["previous_read_at"]&.slice(0, 19) }
      assert_equal [nil, "30.000", "10800.000"], rows.map { |item| item["discovery_gap_seconds"] }
    end
  end

  def test_status_tells_a_stale_failing_or_full_page_trader_from_a_quiet_one
    with_database do
      observe([position(1)], T0)
      @watch.record_failure(CODE, T0 + 60, "OKX responded with HTTP 502 " + "x" * 500)
      @watch.record_full_page(OTHER, T0 + 61)
      by_code = @watch.status(now: T0 + 120).to_h { |item| [item["unique_code"], item] }
      failed = by_code.fetch(CODE)
      assert_equal ["error", "1", "120.000"], failed.values_at("last_outcome", "open_positions", "complete_read_age_seconds")
      assert_equal 200, failed["last_error"].length
      assert_equal T0.utc.strftime("%Y-%m-%d %H:%M:%S"), failed["last_complete_read_at"].slice(0, 19), "a failure keeps the last complete read"
      full = by_code.fetch(OTHER)
      assert_equal ["full_page", nil, nil], full.values_at("last_outcome", "last_complete_read_at", "complete_read_age_seconds")
      observe([position(1)], T0 + 180)
      healthy = @watch.status(now: T0 + 200).find { |item| item["unique_code"] == CODE }
      assert_equal ["ok", nil, "20.000"], healthy.values_at("last_outcome", "last_error", "complete_read_age_seconds")
    end
  end

  # Quotes without OKX: every instrument is fresh at one price, or unavailable when asked to be.
  class FixedQuotes
    attr_reader :asked

    def initialize(status: "fresh")
      @status = status
      @asked = []
    end

    def quotes(instruments)
      @asked << instruments
      instruments.uniq.to_h { |name| [name, { "instrument" => name, "status" => @status, "last" => @status == "fresh" ? "100.5" : nil }] }
    end
  end

  def test_the_positions_view_carries_the_quote_of_each_known_contract
    with_database do
      observe([], T0)
      hidden = position(2, "hidden" => true, "instrument" => nil, "open_price" => nil, "size" => nil, "mark_price" => nil, "opened_at" => nil, "opened_at_ms" => nil)
      observe([position(1), hidden, position(3, instrument: "ETH-USDT-SWAP")], T0 + 5)
      quotes = FixedQuotes.new
      status, body = call(Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: quotes), "/v1/watch/leaders/positions")
      assert_equal 200, status
      by_id = body.dig("data", "positions").to_h { |item| [item["sub_position_id"], item["quote"]] }
      assert_equal %w[BTC-USDT-SWAP 100.5], by_id["1"].values_at("instrument", "last")
      assert_nil by_id["2"], "a contract OKX hides has no quote"
      assert_equal "ETH-USDT-SWAP", by_id["3"]["instrument"]
      assert_equal [%w[BTC-USDT-SWAP ETH-USDT-SWAP]], quotes.asked
      _, down = call(Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: FixedQuotes.new(status: "unavailable")), "/v1/watch/leaders/positions")
      assert_equal ["unavailable", nil], down.dig("data", "positions").first["quote"].values_at("status", "last")
    end
  end

  def call(app, path, query: "", token: "test-secret")
    status, _, output = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query,
                                 "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
    [status, JSON.parse(output.join)]
  end

  def test_http_view_is_private_validated_and_read_only
    with_database do
      observe([], T0)
      observe([position(1)], T0 + 5)
      app = Lab::HTTPApp.new(token: "test-secret", store: @store, market_quotes: FixedQuotes.new)
      status, body = call(app, "/v1/watch/leaders/events", query: "kind=opened&limit=10")
      assert_equal 200, status
      assert_equal %w[1], body.dig("data", "events").map { |item| item["sub_position_id"] }
      status, body = call(app, "/v1/watch/leaders/lag")
      assert_equal [200, "1"], [status, body.dig("data", "lag").find { |item| item["unique_code"].nil? }["measured"]]
      assert_equal 401, call(app, "/v1/watch/leaders/events", token: "wrong").first
      assert_equal 422, call(app, "/v1/watch/leaders/events", query: "unique_code=../x").first
      assert_equal 422, call(app, "/v1/watch/leaders/events", query: "limit=0").first
      assert_equal 422, call(app, "/v1/watch/leaders/events", query: "secret=1").first
      assert_equal 422, call(app, "/v1/watch/leaders/lag", query: "limit=1").first
      status, body = call(app, "/v1/watch/leaders/status")
      assert_equal [200, ["ok"]], [status, body.dig("data", "targets").map { |item| item["last_outcome"] }]
      assert_equal 422, call(app, "/v1/watch/leaders/status", query: "x=1").first
      status, body = call(app, "/v1/watch/leaders/positions", query: "unique_code=#{CODE}&status=open")
      assert_equal [200, [%w[1 open]]], [status, body.dig("data", "positions").map { |item| item.values_at("sub_position_id", "status") }]
      assert_equal %w[BTC-USDT-SWAP fresh], body.dig("data", "positions").first["quote"].values_at("instrument", "status")
      assert_equal 422, call(app, "/v1/watch/leaders/positions", query: "status=gone").first
      assert_equal 422, call(app, "/v1/watch/leaders/positions", query: "kind=opened").first
      assert_equal 503, call(Lab::HTTPApp.new(token: "test-secret", store: nil), "/v1/watch/leaders/events").first
    end
  end
end
