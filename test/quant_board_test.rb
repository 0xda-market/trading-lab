# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../lib/zero_x_da/trading_lab/http_app"

# The board needs no database. The scorer runs against a real PostgreSQL named by
# TRADING_LAB_TEST_DATABASE_URL. It drops and rebuilds the trading_lab schema, so point it
# only at a disposable database.
class QuantBoardTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Board = Lab::QuantBoard
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  ROWS = File.readlines(File.expand_path("../examples/quant-synthetic.jsonl", __dir__)).map { |line| JSON.parse(line) }
  T0 = Time.utc(2026, 12, 28, 14, 25).to_i

  def window(index, price: nil, won: true, mismatch: false)
    trade = { "status" => "skip", "p_up" => 0.5 }
    if price
      pnl = BigDecimal(won ? "5" : "0") - BigDecimal(price) * 5
      trade = { "status" => "paper_fill", "side" => "up", "price" => price, "fee" => "0.0", "pnl" => pnl.to_s("F"), "p_up" => 0.9 }
    end
    models = Lab::QuantReplay::MODELS.to_h { |name| [name, trade] }
    [T0 + index * 300, { "outcome" => won ? "up" : "down", "mismatch" => mismatch, "models" => models }, nil]
  end

  def lost(index, reason = "incomplete spot series") = [T0 + index * 300, nil, reason]

  # `index` is the newest window that must be finished.
  def board(windows, index:, complete: true)
    Board.call(windows, now: Time.at(T0 + index * 300 + Board::DUE), complete: complete)
  end

  def later(row, seconds)
    JSON.parse(JSON.generate(row).gsub(/\b1\d{12}\b/) { |ms| (ms.to_i + seconds * 1000).to_s }
                   .gsub(/\b1\d{9}\b/) { |s| (s.to_i + seconds).to_s })
  end

  def test_nothing_recorded_explains_why
    data = board([lost(0, "unexpected frame"), lost(1, "unexpected frame")], index: 1)
    assert_equal({ "recorded" => 0, "rejected" => 2 }, data["windows"])
    assert_equal({ "unexpected frame" => 2 }, data["rejected_reasons"])
    refute data.key?("models")
    assert_equal 0, board([], index: 0).dig("windows", "recorded")
  end

  def test_everything_counts_from_the_first_recorded_window
    windows = [lost(-2, "unexpected frame"), window(0, price: "0.6"), lost(1), lost(2), window(4, price: "0.5", won: false, mismatch: true), window(5)]
    data = board(windows.reverse, index: 7)
    assert_equal({ "first" => "2026-12-28T14:25:00Z", "last" => "2026-12-28T14:50:00Z", "due" => 8, "recorded" => 3,
                   "lost_in_a_row" => 2, "mismatches" => 1 }, data["windows"])
    assert_equal [["2026-12-28T14:30:00Z", 2, "incomplete spot series"], ["2026-12-28T14:40:00Z", 1, nil], ["2026-12-28T14:55:00Z", 2, nil]],
                 data["gaps"].map { |gap| gap.values_at("from", "windows", "reason") }
    # 2 * 5 shares * sqrt(0.6 * 0.4 + 0.5 * 0.5)
    assert_equal({ "trades" => 2, "wins" => 1, "break_even_wins" => 2, "net_pnl" => "-0.5", "luck" => 7.0 }, data["models"]["kalman_twap"])
    assert_equal [["2026-12-28T14:45:00Z", "-2.5", "-0.5"], ["2026-12-28T14:25:00Z", "2.0", "2.0"]],
                 data["trades"].map { |trade| trade.values_at("start", "pnl", "net") }
    assert_equal [["2026-12-28T14:45:00Z", "-0.5", 7.0, 2]], data["curve"]
    assert_equal [1, "2027-01-04T14:25:00Z"], data["week"].values_at("number", "ends_at")
    assert_empty data["weeks"]
  end

  def test_a_verdict_is_given_when_the_week_ends
    windows = (0...30).map { |i| window(i, price: "0.5") } + [window(2015), window(2016, price: "0.5", won: false)]
    assert_empty board(windows.first(30), index: 2014)["weeks"]
    ended = board(windows.first(31), index: 2015)
    assert_equal [[1, "above zero", "2027-01-04T14:25:00Z", 30]], ended["weeks"].map { |week| week.values_at("number", "verdict", "ended_at", "trades") }
    # The account goes on and the verdict of a past week does not change.
    second = board(windows, index: 2016)
    assert_equal ended["weeks"], second["weeks"]
    assert_equal [2, "2027-01-11T14:25:00Z"], second["week"].values_at("number", "ends_at")
    assert_equal 31, second["models"]["kalman_twap"]["trades"]
    assert_empty second["gaps"]
  end

  def test_an_empty_account_makes_no_more_trades
    windows = (0..45).map { |i| window(i, price: "0.45", won: false) }
    main = board(windows, index: 45)["models"]["kalman_twap"]
    # 44 trades of 2.25 cost 99, and the last 1 cannot pay for another.
    assert_equal [44, "-99.0"], main.values_at("trades", "net_pnl")
  end

  def test_windows_judged_alone_add_up_to_the_whole_replay
    rows = [ROWS.first, later(ROWS.last, 900)]
    scorer = Lab::QuantScores.new(nil)
    windows = rows.map { |row| [row["start"], scorer.send(:judge, row, row["start"].to_s), nil] }
    data = Board.call(windows, now: Time.at(rows.last["start"] + Board::DUE), complete: true)
    whole = Lab::QuantReplay.call(rows).dig("summary", "all")
    assert(whole.values.any? { |model| model["fills"].positive? })
    data["models"].each { |name, model| assert_equal whole[name].values_at("fills", "wins", "net_pnl"), model.values_at("trades", "wins", "net_pnl") }
  end

  # --- the scorer and the route -----------------------------------------------------------------

  def database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    Lab::ResearchStore.new(URL).tap do |store|
      store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
      store.migrate!
    end
  end

  def put(root, name, file, text)
    folder = File.join(root, name.to_s)
    Dir.mkdir(folder) unless File.directory?(folder)
    File.write(File.join(folder, file), text)
  end

  def test_each_finished_window_is_scored_once
    store = database
    Dir.mktmpdir do |root|
      first = ROWS.first["start"]
      put(root, first, "row.jsonl", JSON.generate(ROWS.first))
      put(root, first + 300, "rejected", "collect-quant: HTTP 503\n")
      put(root, first + 600, "audit.jsonl", "")
      put(root, first + 900, "rejected", "collect-qu")
      put(root, first + 1200, "row.jsonl", JSON.generate(ROWS.first))
      errors = StringIO.new
      pauses = []
      scores = Lab::QuantScores.new(store, root: root, wait: ->(s) { pauses << s }, logger: errors)
      refute scores.complete?
      2.times { scores.tick }
      assert scores.complete?
      assert_equal [[first, true, nil], [first + 300, false, "HTTP N"]], scores.windows.map { |start, result, reason| [start, !result.nil?, reason] }
      # One row was replayed once, and the row of another window was refused once.
      assert_equal [1, 1], [pauses.size, errors.string.lines.size]
      assert_includes errors.string, "window belongs to another directory"

      put(root, first + 900, "rejected", "collect-quant: late book\n")
      scores.tick
      assert_equal "late book", scores.windows.last.last
      assert_raises(Lab::ResearchStore::Unavailable) { store.with { |db| db.exec("DELETE FROM trading_lab.quant_windows") } }
    end
  end

  def test_a_failed_scan_is_not_complete
    errors = StringIO.new
    scores = Lab::QuantScores.new(Object.new.tap { |store| def store.with = raise(Lab::ResearchStore::Unavailable) }, logger: errors)
    scores.tick
    refute scores.complete?
    assert_includes errors.string, "Unavailable"
  end

  def test_scan_expires_and_a_failure_invalidates_a_previous_success
    now = 0
    scores = Lab::QuantScores.new(nil, monotonic: -> { now }, logger: StringIO.new)
    fail_scan = false
    during = []
    scores.define_singleton_method(:scan) do
      during << complete?
      raise Lab::ResearchStore::Unavailable if fail_scan
    end
    scores.tick
    assert scores.complete?
    fail_scan = true
    scores.tick
    refute scores.complete?
    fail_scan = false
    scores.tick
    assert scores.complete?
    assert_equal [false, false, false], during
    now += 3 * Lab::QuantScores::INTERVAL
    refute scores.complete?
  end

  def test_the_route_needs_the_token_and_a_scorer
    quant = Object.new
    windows = [window(0, price: "0.6")]
    quant.define_singleton_method(:windows) { windows }
    scan = Object.new
    quant.define_singleton_method(:scan_token) { scan }
    app = Lab::HTTPApp.new(token: "test-secret", store: nil, quant: quant, clock: -> { Time.at(T0 + 660).utc })
    call = lambda do |target, token|
      status, _, body = target.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/paper/quant", "QUERY_STRING" => "", "HTTP_AUTHORIZATION" => "Bearer #{token}")
      [status, JSON.parse(body.join)]
    end
    status, body = call.call(app, "test-secret")
    assert_equal [200, "2.0", true], [status, body.dig("data", "models", "kalman_twap", "net_pnl"), body.dig("data", "complete")]
    assert body.dig("data", "scan_fresh")
    scan = nil
    pending = call.call(app, "test-secret").last.fetch("data")
    assert_equal [false, false], pending.values_at("complete", "scan_fresh")
    scan = Object.new
    assert call.call(app, "test-secret").last.dig("data", "scan_fresh")
    scan = Object.new
    quant.define_singleton_method(:windows) { scan = nil; windows }
    refute call.call(app, "test-secret").last.dig("data", "complete")
    assert_equal 401, call.call(app, "wrong").first
    assert_equal [503, "store_unavailable"], call.call(Lab::HTTPApp.new(token: "test-secret", store: nil), "test-secret").then { |code, reply| [code, reply["error"]] }
  end
end
