# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require_relative "../lib/zero_x_da/trading_lab/lead_screener"
require_relative "../lib/zero_x_da/trading_lab/lead_screen_store"
require_relative "../lib/zero_x_da/trading_lab/lead_watcher"
require_relative "../lib/zero_x_da/trading_lab/http_app"
require_relative "support/fake_candles"

# The rule needs no database; recording, the watcher's use of a screening and the HTTP view run
# against a real PostgreSQL named by TRADING_LAB_TEST_DATABASE_URL (it drops and rebuilds the
# trading_lab schema, so point it only at a disposable database).
class LeadScreenerTest < Minitest::Test
  Lab = ZeroXDA::TradingLab
  Screener = Lab::LeadScreener
  URL = ENV["TRADING_LAB_TEST_DATABASE_URL"].to_s
  T0 = Time.utc(2026, 11, 1)

  def result(copied: 30, rejected: 3, ret: "0.05", drawdown: "0.04", days: 20)
    { "copied" => copied, "rejected" => rejected, "return" => ret, "max_drawdown" => drawdown, "win_rate" => "0.6",
      "baseline_pnl" => "60", "delay_drag" => "2", "cost_drag" => "10",
      "period" => { "from" => T0.iso8601(3), "to" => (T0 + days * 86_400).iso8601(3) } }
  end

  # --- the rule -------------------------------------------------------------------------------

  def test_a_trader_passes_only_when_his_follower_earned_on_enough_spread_out_copyable_trades
    passed, reason, score, metrics = Screener.assess(result)
    assert_equal [true, nil, "1.25"], [passed, reason, score], "score is return over drawdown: 0.05 / 0.04"
    assert_equal ["0.05", "0.04", 30, 3, "0.0909", "20.0"], metrics.values_at("follower_return", "max_drawdown", "copied", "rejected", "rejected_share", "period_days")
  end

  def test_each_way_to_fail_has_its_reason
    {
      result(copied: 19) => "too_few_trades",
      result(copied: 20, rejected: 9) => "not_replicable",
      result(days: 6) => "too_short",
      result(ret: "0") => "follower_loses",
      result(ret: "-0.01") => "follower_loses",
      result(drawdown: "0.21") => "drawdown_too_deep"
    }.each do |replayed, reason|
      passed, got, = Screener.assess(replayed)
      assert_equal [false, reason], [passed, got], replayed.inspect
    end
  end

  def test_a_tiny_drawdown_does_not_make_the_score_infinite
    assert_equal "2.5", Screener.assess(result(ret: "0.05", drawdown: "0"))[2]
  end

  # --- the held-out later part ------------------------------------------------------------------

  def test_the_window_is_divided_in_time_and_a_copy_still_held_at_the_cut_is_in_neither_part
    positions = history(10, move: 1, days: 10)
    cut = positions[7]["opened_at_ms"]
    positions[3]["closed_at_ms"] = cut - 375_000   # the delay and the longest wait for a fill end exactly at the cut
    positions[4]["closed_at_ms"] = cut - 374_999   # a millisecond later his exit could be filled after the cut
    positions[5]["closed_at_ms"] = cut + 3_600_000 # the leader still holds it at the cut
    positions[6]["closed_at_ms"] = cut - 30_000    # the leader is out, the follower not yet
    parts = Screener.split(positions, 75_000)

    assert_equal({ "cut_at" => Time.at(cut / 1000).utc.iso8601(3), "positions" => 10, "selection" => 4, "holdout" => 3, "open_at_cut" => 3 }, parts["counts"])
    assert_equal [cut, %w[1 2 3 4], %w[8 9 10], %w[5 6 7]],
                 [parts["cut"]] + parts.values_at("earlier", "later", "open").map { |part| part.map { |row| row["sub_position_id"] } }
    assert(parts["later"].all? { |row| row["opened_at_ms"] >= cut }, "nothing held out was opened before the cut")
    none = Screener.split(positions.first(3), 75_000)
    assert_equal [nil, 3, 0, 0], none["counts"].values_at("cut_at", "selection", "holdout", "open_at_cut"), "too few positions to hold any out"
  end

  def test_marks_of_bars_still_forming_at_the_cut_are_dropped_from_the_earlier_part
    hour = 3_600_000
    quotes = { "mark_bar" => "1H", "requests" => 2, "quotes" => { 0 => { "path" => [[10 * hour + 60_000, "9", "8", "8.5"], [11 * hour, "9", "8", "8.5"], [12 * hour, "20", "1", nil]] } } }
    assert_equal [10 * hour + 60_000, 11 * hour], Screener.known_at(quotes, 12 * hour + 1)["quotes"][0]["path"].map(&:first), "the bar from 12:00 ends after a cut at 12:00:00.001"
    assert_equal 3, Screener.known_at(quotes, 13 * hour)["quotes"][0]["path"].size, "a bar that ends at the cut is known at the cut"
    assert_equal 1, Screener.known_at(quotes, 11 * hour + 1)["quotes"][0]["path"].size, "a first bar stamped at the entry is still judged by when it ends"
    assert_same quotes, Screener.known_at(quotes, nil)
    assert_equal 3, quotes["quotes"][0]["path"].size, "the quotes the whole window is replayed on are left as they were"
  end

  # The window replayed whole and as its two parts, as a screening does it.
  def replayed(positions)
    replay = Lab::CopyReplay.new(Screener::REPLAY)
    parts = Screener.split(positions, replay.delay_ms)
    earlier, later, open = parts.values_at("earlier", "later", "open")
    quotes = FakeQuotes.new
    [replay.call(earlier + later + open, quotes.call(earlier + later + open, replay.delay_ms)), replay.call(earlier, quotes.call(earlier, replay.delay_ms)),
     replay.call(later, quotes.call(later, replay.delay_ms)), parts["counts"]]
  end

  def test_the_earlier_part_selects_and_ranks_and_the_later_part_can_only_veto
    passed, reason, score, metrics = Screener.judge(*replayed(history(40, move: 2)))
    assert_equal [true, nil], [passed, reason]
    assert_equal [40, 28, 12], [metrics["copied"], metrics.dig("selection", "copied"), metrics.dig("holdout", "copied")]
    assert_equal [28, 12, 0], metrics["split"].values_at("selection", "holdout", "open_at_cut")

    passed, reason, same_score, metrics = Screener.judge(*replayed(history(40, move: 2, later: -1)))
    assert_equal [false, "holdout_loses", score], [passed, reason, same_score]
    assert_operator BigDecimal(metrics.dig("holdout", "follower_return")), :<, 0
    assert_operator BigDecimal(metrics["follower_return"]), :>, 0, "the undivided window is in plus: judged whole, this trader would have passed"

    assert_equal [true, score], Screener.judge(*replayed(history(40, move: 2, later: 9))).values_at(0, 2), "a better later part never lifts the score"
    assert_equal [false, "follower_loses"], Screener.judge(*replayed(history(40, move: -1, later: 9))).first(2), "the earlier part's reason stands"
    assert_equal [false, "holdout_too_few"], Screener.judge(*replayed(history(32, move: 2))).first(2), "9 later copies confirm nothing"
    assert_equal [false, "too_few_trades"], Screener.judge(*replayed(history(3, move: 2))).first(2)
  end

  def later_part(history_positions)
    Screener.judge(*replayed(history_positions)).then { |judged| [judged[0], judged[1], judged.last["holdout"]] }
  end

  def test_a_loss_among_noisy_copies_is_noise_and_only_a_clear_one_removes_a_trader
    # 12 later copies that move +6 and -7 in turn: a mean below zero, but nowhere near clear for so much spread.
    passed, reason, held = later_part(history(40, move: 2, later: [6, -7]))
    assert_equal [true, nil], [passed, reason], "a loss of a few tenths of a percent over 12 noisy copies is noise: #{held.inspect}"
    assert_operator BigDecimal(held["follower_return"]), :<, 0, "it is a loss, which a plain 'must be in plus' rule removed"
    assert_operator BigDecimal(held["mean_t"]), :>, BigDecimal("-1.28")
    # +3 and -9 in turn: -3 a copy, with the same spread, is clearly below zero.
    passed, reason, held = later_part(history(40, move: 2, later: [3, -9]))
    assert_equal [false, "holdout_loses"], [passed, reason], held.inspect
    assert_operator BigDecimal(held["mean_t"]), :<, BigDecimal("-1.28")
  end

  def test_the_later_part_keeps_the_limits_of_risk_even_when_it_is_in_plus
    # Three copies lose 90% of their stake in a row, then nine earn: in plus, but 27% down at the worst.
    passed, reason, held = later_part(history(40, move: 2, later: [-90, -90, -90, 40, 40, 40, 40, 40, 40, 40, 40, 40]))
    assert_equal [false, "holdout_drawdown_too_deep"], [passed, reason], held.inspect
    assert_operator BigDecimal(held["follower_return"]), :>, 0
    assert_operator BigDecimal(held["max_drawdown"]), :>, Lab::LeadHoldout::MAX_DRAWDOWN
  end

  def test_a_later_part_the_fixed_stake_cannot_follow_is_no_confirmation
    hour = 3_600_000
    start = T0.to_i * 1000
    sequential = (0...70).map { |index| window_position(index, start + index * 6 * hour, start + index * 6 * hour + hour, 2) }
    # Two batches of 15 positions open together and are held: only about nine fit the cash of 1000 each time.
    batches = [500, 600].flat_map.with_index do |opens, batch|
      (0...15).map { |index| window_position(70 + batch * 15 + index, start + opens * hour + index * 60_000, start + (opens + 20) * hour, 2) }
    end
    passed, reason, held = later_part(sequential + batches)
    assert_equal [false, "holdout_not_replicable"], [passed, reason], held.inspect
    assert_operator BigDecimal(held["rejected_share"]), :>, Lab::LeadHoldout::MAX_REJECTED_SHARE
    assert_operator held["copied"], :>=, Lab::LeadHoldout::MIN_COPIED
  end

  def test_the_mean_over_its_standard_error
    t = ->(*pnls) { Lab::LeadHoldout.mean_t("trades" => pnls.map { |pnl| { "pnl" => pnl.to_s } }) }
    assert_in_delta 3.4641, t.call(1, 2, 3).to_f, 0.0001, "mean 2, standard deviation 1, standard error 1/sqrt(3)"
    assert_in_delta(-3.4641, t.call(-1, -2, -3).to_f, 0.0001)
    assert_nil t.call(5, 5, 5, 5), "no spread, nothing to measure"
    assert_nil t.call(5), "one copy has no spread either"
  end

  def test_the_later_part_keeps_the_earlier_parts_limits
    assert_equal [Screener::MAX_REJECTED_SHARE, Screener::MAX_DRAWDOWN], [Lab::LeadHoldout::MAX_REJECTED_SHARE, Lab::LeadHoldout::MAX_DRAWDOWN]
  end

  def test_a_window_needs_34_positions_for_a_trader_to_pass
    assert_equal [false, "holdout_too_few", 24, 9], Screener.judge(*replayed(history(33, move: 2))).then { |judged| judged.first(2) + judged.last["split"].values_at("selection", "holdout") },
                 "three tenths of 33, rounded down, is 9 later positions"
    assert_equal [true, nil, 24, 10], Screener.judge(*replayed(history(34, move: 2))).then { |judged| judged.first(2) + judged.last["split"].values_at("selection", "holdout") }
    held = history(34, move: 2).then { |positions| positions.each_with_index.map { |position, index| index < 5 ? position.merge("closed_at_ms" => positions.last["opened_at_ms"]) : position } }
    assert_equal [false, "too_few_trades", 19, 10], Screener.judge(*replayed(held)).then { |judged| judged.first(2) + judged.last["split"].values_at("selection", "holdout") },
                 "five of the 24 still held at the cut leave 19 earlier copies"
    tied = history(33, move: 2).tap { |positions| positions[23] = positions[23].merge("opened_at_ms" => positions[24]["opened_at_ms"], "closed_at_ms" => positions[24]["closed_at_ms"]) }
    assert_equal [true, 23, 10], Screener.judge(*replayed(tied)).then { |judged| [judged.first] + judged.last["split"].values_at("selection", "holdout") },
                 "a position opened in the very millisecond of the cut is a later one too"
    assert_equal [35, 15], Screener.split(history(50, move: 2), 75_000)["counts"].values_at("selection", "holdout"), "the parts of the 50 fallback"
  end

  def test_the_later_parts_measure_the_choice_the_earlier_parts_made
    a, b, c, d, e = codes(5)
    leaders = FakeLeaders.new([a, b, c, d, e].map { |code| trader(code) },
                              a => history(40, move: 2, later: 1), b => history(40, move: 3, later: -2), c => history(40, move: 1, later: 5),
                              d => history(40, move: -2, later: 3), e => history(5, move: 3))
    screening = screener(leaders).call(candidates: 5)
    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }

    # c did better later, but the rank is the earlier part's; b earned only where he was chosen.
    assert_equal [[a, 1], [c, 2]], screening["results"].select { |item| item["passed"] }.sort_by { |item| item["rank"] }.map { |item| [item["unique_code"], item["rank"]] }
    assert_equal [false, "holdout_loses", nil], by_code[b].values_at("passed", "reason", "rank")
    assert_equal %w[follower_loses too_few_trades], [by_code[d]["reason"], by_code[e]["reason"]]

    later = ->(code) { BigDecimal(by_code[code].dig("metrics", "holdout", "follower_return")) }
    held = Lab::LeadHoldout.summary(screening["results"])
    assert_equal ["0.3", 10, 2], held.values_at("share", "min_copied", "confirmed")
    assert_equal({ "traders" => 3, "measured" => 3, "follower_earned" => 2, "average_return" => ((later[a] + later[b] + later[c]) / 3).round(6).to_s("F") }, held["selected"])
    assert_equal({ "traders" => 2, "measured" => 1, "follower_earned" => 1, "average_return" => later[d].round(6).to_s("F") }, held["not_selected"],
                 "a trader with too few later copies is counted, not averaged")
    assert_nil Lab::LeadHoldout.summary([{ "passed" => true, "reason" => nil, "metrics" => { "follower_return" => "0.1" } }]), "a screening kept before parts were"
    assert_nil Lab::LeadHoldout.summary([{ "passed" => false, "reason" => "unavailable", "metrics" => {} }])

    average = ((later[a] + later[b] + later[c]) / 3).round(6).to_s("F")
    assert_equal "selected on the earlier part 3 (2 of 3 measured earned later, average later return #{average}); " \
                 "not selected 2 (1 of 1 measured earned later, average later return #{later[d].round(6).to_s('F')})", Lab::LeadHoldout.line(held)
  end

  def test_a_side_nobody_was_measured_on_is_not_logged_as_a_result
    few = Lab::LeadHoldout.summary(screener(FakeLeaders.new([trader("A" * 16)], "A" * 16 => history(32, move: 2))).call(candidates: 1)["results"])
    assert_equal [{ "traders" => 1, "measured" => 0, "follower_earned" => 0, "average_return" => nil }, 0], [few["selected"], few.dig("not_selected", "traders")]
    assert_equal "selected on the earlier part 1 (none with enough later copies to measure); not selected 0", Lab::LeadHoldout.line(few)
    refute_match(/0 of 0|return\s*-?$/, Lab::LeadHoldout.line(few))
  end

  def test_serving_a_kept_screening_loads_neither_the_screener_nor_the_replay
    library = File.expand_path("../lib/zero_x_da/trading_lab", __dir__)
    script = "require '#{library}/lead_screen_store'; " \
             "print %i[LeadScreenStore LeadHoldout LeadScreener CopyReplay CopyQuotes].select { |name| ZeroXDA::TradingLab.const_defined?(name) }.join(' ')"
    assert_equal "LeadScreenStore LeadHoldout", IO.popen([RbConfig.ruby, "-W0", "-e", script], &:read)
  end

  # --- nothing after the cut reaches the earlier part ----------------------------------------------

  MINUTE = 60_000
  BASE = 1_761_984_000_000 # a 4H bar boundary
  CUT = BASE + (28 * 480 + 30) * MINUTE
  OTHERS = %w[ETH SOL XRP DOGE ADA LINK AVAX DOT LTC BCH TRX UNI].map { |coin| "#{coin}-USDT-SWAP" }.freeze

  # OKX candles scripted per instrument; one that is not scripted stays at 100.
  class Market
    def initialize(scripts) = @scripts = scripts.transform_values { |prices| FakeCandles.new(prices) }

    def range(instrument, *rest) = (@scripts[instrument] ||= FakeCandles.new({ 0 => "100" })).range(instrument, *rest)
  end

  def placed(id, instrument, side, opened, closed, close_price)
    { "sub_position_id" => id.to_s, "instrument" => instrument, "side" => side, "open_price" => "100", "close_price" => close_price,
      "opened_at_ms" => opened, "closed_at_ms" => closed,
      "opened_at" => Time.at(Rational(opened, 1000)).utc.iso8601(3), "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3) }
  end

  # 28 one-hour BTC shorts, eight hours apart and all out long before CUT, with the prices that make
  # the follower earn 2% on each. With `spike`, the price more than doubles for the three minutes
  # before each entry: no one-minute mark of the copy sees it, every wider bar over the entry does.
  def earlier_shorts(spike:)
    prices = { 0 => "100" }
    positions = (0...28).map do |index|
      opened = BASE + (index * 480 + 30) * MINUTE
      prices.merge!(opened - 2 * MINUTE => "250", opened + MINUTE => "100") if spike
      prices.merge!(opened + 30 * MINUTE => "98", opened + 90 * MINUTE => "100")
      placed(index + 1, "BTC-USDT-SWAP", "short", opened, opened + 60 * MINUTE, "98")
    end
    [positions, prices]
  end

  # 12 longs from CUT on, eight hours apart, each on the next of `instruments` and held `hold` minutes.
  def later_longs(instruments, hold:)
    (0...12).map { |index| placed(29 + index, instruments[index % instruments.size], "long", CUT + index * 480 * MINUTE, CUT + (index * 480 + hold) * MINUTE, "102") }
  end

  def screened(history, scripts, **limits)
    code = codes(1).first
    quotes = Lab::CopyQuotes.new(candles: Market.new(scripts), **limits)
    screener(FakeLeaders.new([trader(code)], code => history), quotes).call(candidates: 1)["results"].first
  end

  # One earlier part, screened with three different continuations after the cut.
  def continuations
    earlier, btc = earlier_shorts(spike: true)
    rising = (0...12).to_h { |index| [CUT + (index * 480 + 30) * MINUTE, "102"] }.merge((0...12).to_h { |index| [CUT + (index * 480 + 90) * MINUTE, "100"] })
    crash = OTHERS.to_h { |instrument| [instrument, { 0 => "100", CUT + 1440 * MINUTE => "70" }] }
    spiking = btc.merge(CUT + MINUTE => "400", CUT + 10 * MINUTE => "100")
    {
      # As quiet as the earlier part: even quoted as one window, everything gets one-minute marks.
      calm: screened(earlier + later_longs(["BTC-USDT-SWAP"], hold: 60), { "BTC-USDT-SWAP" => btc.merge(rising) }, max_requests: 100),
      # Twelve other instruments, held twelve days and losing, while BTC spikes right after the cut:
      # quoted as one window with these, the earlier part would get 4H marks.
      spans: screened(earlier + later_longs(OTHERS, hold: 12 * 1440), crash.merge("BTC-USDT-SWAP" => spiking), max_requests: 100),
      # Held thirty days: quoted as one window with these, nothing would fit the request budget.
      pressure: screened(earlier + later_longs(OTHERS, hold: 30 * 1440), crash.merge("BTC-USDT-SWAP" => spiking), max_requests: 100)
    }
  end

  def test_later_instruments_spans_prices_and_budget_pressure_never_move_the_earlier_part
    results = continuations
    selection = results.transform_values { |item| item.dig("metrics", "selection") }
    assert_equal [28, 0], selection[:calm].values_at("copied", "rejected")
    assert_operator BigDecimal(selection[:calm]["max_drawdown"]), :<, BigDecimal("0.001"), "one-minute marks: no copy sees the spike before its entry"
    assert_operator BigDecimal(selection[:calm]["follower_return"]), :>, 0
    assert_equal [selection[:calm]] * 3, selection.values, "the earlier part's metrics are the same whatever came after the cut"
    assert_equal [results[:calm]["score"]] * 3, results.values.map { |item| item["score"] }, "and so is the score that ranks the trader"
    assert_equal [[28, 12, 0]] * 3, results.values.map { |item| item.dig("metrics", "split").values_at("selection", "holdout", "open_at_cut") }
    assert_equal [true, nil], results[:calm].values_at("passed", "reason")
    assert_equal [%w[holdout_too_few holdout_loses]] * 2, [results[:spans], results[:pressure]].map { |item| [item["reason"]] | %w[holdout_too_few holdout_loses] },
                 "what came after the cut can only veto"
  end

  def test_a_bar_that_ends_after_the_cut_never_marks_the_earlier_part
    earlier, btc = earlier_shorts(spike: false)
    # The last earlier copy is entered 68 minutes before the cut and left 8 minutes before it. The
    # marks are hourly, so the bar of its exit runs half an hour past the cut.
    earlier[-1] = placed(28, "BTC-USDT-SWAP", "short", CUT - 70 * MINUTE, CUT - 10 * MINUTE, "98")
    btc = btc.merge(CUT - 60 * MINUTE => "110", CUT - 55 * MINUTE => "98")
    history = earlier + later_longs(["BTC-USDT-SWAP"], hold: 120)
    quiet = screened(history, { "BTC-USDT-SWAP" => btc }, max_marks: 100)
    # Five minutes after the cut the price quadruples: marked at that bar, the short would be wiped out.
    spiked = screened(history, { "BTC-USDT-SWAP" => btc.merge(CUT + 5 * MINUTE => "400", CUT + 10 * MINUTE => "100") }, max_marks: 100)

    assert_equal quiet.dig("metrics", "selection"), spiked.dig("metrics", "selection")
    assert_equal quiet["score"], spiked["score"]
    assert_equal 28, quiet.dig("metrics", "selection", "copied")
    assert_operator BigDecimal(quiet.dig("metrics", "selection", "max_drawdown")), :>, BigDecimal("0.009"), "a bar that ended before the cut still marks the copy"
    assert_operator BigDecimal(quiet.dig("metrics", "selection", "follower_return")), :>, 0
  end

  # --- the run, with OKX scripted -----------------------------------------------------------------

  class FakeLeaders
    attr_reader :pages

    def initialize(traders, histories)
      @traders = traders
      @histories = histories
      @pages = []
    end

    def ranks(options)
      @pages << options
      page = options.fetch("page")
      { "traders" => @traders.each_slice(Screener::LEADER_PAGE).to_a.fetch(page - 1, []) }
    end

    def position_history(code)
      step = @histories.fetch(code)
      raise step if step.is_a?(Exception)
      { "positions" => step }
    end
  end

  # Fills every position at its leader's own prices, a second after the follower's delay, unless told to refuse.
  class FakeQuotes
    attr_reader :sizes

    def initialize(over_budget: [])
      @over_budget = over_budget
      @sizes = []
    end

    def call(positions, delay_ms)
      @sizes << positions.size
      raise ArgumentError, "too many positions to quote in one replay; lower max_positions" if @over_budget.include?(positions.size)
      quotes = positions.each_with_index.to_h do |position, index|
        [index, { "instrument" => position["instrument"], "entry" => [position["opened_at_ms"] + delay_ms + 1000, position["open_price"]],
                  "exit" => [position["closed_at_ms"] + delay_ms + 1000, position["close_price"]], "path" => [] }]
      end
      { "mark_bar" => nil, "requests" => 1, "quotes" => quotes }
    end
  end

  def trader(code, nickname = "Lead #{code[-2, 2]}")
    { "unique_code" => code, "nickname" => nickname, "pnl_ratio_90d" => "1.5", "win_ratio" => "0.6", "aum" => "1000", "lead_days" => 90 }
  end

  # `count` sequential positions over `days`, each closing `move` away from its open price; the
  # latest three tenths of them, the part a screening holds out, close `later` away instead.
  def history(count, move:, days: 20, later: move)
    step = days * 86_400_000 / count
    (0...count).map do |index|
      opened = T0.to_i * 1000 + index * step
      closed = opened + (step / 2)
      first_later = count - count * 3 / 10
      change = index < first_later ? move : (later.is_a?(Array) ? later[(index - first_later) % later.size] : later)
      { "sub_position_id" => (index + 1).to_s, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10",
        "open_price" => "100", "close_price" => (100 + change).to_s, "opened_at_ms" => opened, "closed_at_ms" => closed,
        "opened_at" => Time.at(Rational(opened, 1000)).utc.iso8601(3), "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3),
        "leader_pnl_ratio" => (change / 10.0).to_s }
    end
  end

  # One position of a window at explicit times; `change` is how far its price moves from 100.
  def window_position(index, opened, closed, change)
    { "sub_position_id" => (index + 1).to_s, "instrument" => "BTC-USDT-SWAP", "side" => "long", "leverage" => "10",
      "open_price" => "100", "close_price" => (100 + change).to_s, "opened_at_ms" => opened, "closed_at_ms" => closed,
      "opened_at" => Time.at(Rational(opened, 1000)).utc.iso8601(3), "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3),
      "leader_pnl_ratio" => (change / 10.0).to_s }
  end

  def codes(count) = (1..count).map { |index| format("%016X", index) }

  def screener(leaders, quotes = FakeQuotes.new, log = [])
    clock = [T0 + 100 * 86_400, T0 + 100 * 86_400 + 600]
    Screener.new(leaders: leaders, quotes: quotes, clock: -> { clock.shift || T0 }, log: ->(line) { log << line })
  end

  def test_a_screening_ranks_the_traders_whose_follower_earned_and_says_why_the_others_did_not
    a, b, c, d = codes(4)
    leaders = FakeLeaders.new([trader(a), trader(b), trader(c), trader(d)],
                              a => history(40, move: 2), b => history(40, move: 4), c => history(40, move: -2), d => history(5, move: 3))
    screening = screener(leaders).call(candidates: 4)

    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }
    assert_equal [[b, 1], [a, 2]], screening["results"].select { |item| item["passed"] }.sort_by { |item| item["rank"] }.map { |item| [item["unique_code"], item["rank"]] }
    assert_equal ["follower_loses", "too_few_trades"], [by_code[c]["reason"], by_code[d]["reason"]]
    assert_equal "1.5", by_code[a].dig("metrics", "leaderboard", "pnl_ratio_90d")
    assert_equal({ "follower_delay_seconds" => 75, "max_positions" => 100 }, screening.dig("options", "replay"))
    assert_equal({ "share" => "0.3", "min_copied" => 10, "max_rejected_share" => "0.3", "max_drawdown" => "0.2", "loss_standard_errors" => "1.28" },
                 screening.dig("options", "holdout"), "a kept screening says by which rule it chose")
  end

  def test_the_pool_follows_the_leaderboard_across_pages_and_stops_at_the_number_asked
    traders = codes(45).map { |code| trader(code) }
    leaders = FakeLeaders.new(traders, traders.to_h { |item| [item["unique_code"], history(40, move: 1)] })
    screening = screener(leaders).call(candidates: 25, ranking: { "sort" => "pnl_ratio" })

    assert_equal 25, screening["results"].size
    assert_equal [1, 2], leaders.pages.map { |options| options["page"] }
    assert_equal %w[pnl_ratio pnl_ratio], leaders.pages.map { |options| options["sort"] }
    assert_raises(ArgumentError) { screener(leaders).call(candidates: 0) }
    assert_raises(ArgumentError) { screener(leaders).call(candidates: 101) }
  end

  def test_a_trader_too_active_to_quote_is_replayed_on_fewer_positions_and_one_failure_never_stops_the_others
    a, b, c = codes(3)
    leaders = FakeLeaders.new([trader(a), trader(b), trader(c)],
                              a => history(100, move: 2, days: 40), b => Lab::OkxLeadTraders::Error.new("OKX responded with HTTP 502"), c => history(40, move: 1))
    quotes = FakeQuotes.new(over_budget: [70])
    log = []
    screening = screener(leaders, quotes, log).call(candidates: 3)

    by_code = screening["results"].to_h { |item| [item["unique_code"], item] }
    assert_equal [true, 50], [by_code[a]["passed"], by_code[a].dig("metrics", "copied")]
    assert_equal [70, 35, 15, 28, 12], quotes.sizes, "the earlier part is quoted on its own and alone decides that the window shrinks"
    assert_equal [false, "unavailable"], by_code[b].values_at("passed", "reason")
    assert by_code[c]["passed"]
    assert(log.any? { |line| line.include?(b) && line.include?("unavailable") })
    never = screener(FakeLeaders.new([trader(a)], a => history(100, move: 2)), FakeQuotes.new(over_budget: [70, 35])).call(candidates: 1)
    assert_equal "too_active_to_quote", never["results"].first["reason"]
  end

  def test_a_later_part_too_active_to_quote_leaves_the_trader_unjudged_and_never_moves_the_cut
    a = codes(1).first
    quotes = FakeQuotes.new(over_budget: [30])
    screening = screener(FakeLeaders.new([trader(a)], a => history(100, move: 2, days: 40)), quotes).call(candidates: 1)
    assert_equal [false, "too_active_to_quote", nil], screening["results"].first.values_at("passed", "reason", "rank")
    assert_equal [70, 30], quotes.sizes, "no second window: its cut would have been chosen by positions after the first one"
  end

  def test_a_stop_ends_the_screening_between_traders
    traders = codes(3).map { |code| trader(code) }
    leaders = FakeLeaders.new(traders, traders.to_h { |item| [item["unique_code"], history(40, move: 1)] })
    calls = 0
    screening = screener(leaders).call(candidates: 3, stop: -> { (calls += 1) > 2 })
    assert_equal 2, screening["results"].size
  end

  # --- recording, the watcher and the HTTP view (real database) ------------------------------------

  def with_database
    flunk "TRADING_LAB_TEST_DATABASE_URL is required in CI" if URL.empty? && ENV["CI"]
    skip "set TRADING_LAB_TEST_DATABASE_URL to a disposable database" if URL.empty?
    @store = Lab::ResearchStore.new(URL)
    @store.with { |db| db.exec("DROP SCHEMA IF EXISTS trading_lab CASCADE") }
    @store.migrate!
    @screens = Lab::LeadScreenStore.new(@store)
    yield
  end

  def run_screening(moves)
    leaders = FakeLeaders.new(moves.keys.map { |code| trader(code) }, moves.transform_values { |move| history(40, move: move) })
    screener(leaders).call(candidates: moves.size)
  end

  def test_the_latest_screening_is_kept_and_its_best_traders_are_chosen
    with_database do
      a, b, c = codes(3)
      assert_nil @screens.latest
      assert_empty @screens.chosen(limit: 10)
      @screens.record(run_screening(a => 2, b => -1))
      id = @screens.record(run_screening(a => 1, b => 3, c => -2))
      latest = @screens.latest
      assert_equal [id, 3, 2], latest.values_at("id", "candidates", "passed")
      assert_equal [[b, true, 1], [a, true, 2], [c, false, nil]], latest["results"].map { |item| item.values_at("unique_code", "passed", "rank") }
      assert_equal "follower_loses", latest["results"].last["reason"]
      assert_equal [b, a], @screens.chosen(limit: 10)
      assert_equal [b], @screens.chosen(limit: 1)
      assert_equal [2, 2, 1], [latest.dig("holdout", "selected", "traders"), latest.dig("holdout", "confirmed"), latest.dig("holdout", "not_selected", "traders")]
      assert_equal [latest["holdout"], 1], @screens.latest(limit: 1).then { |one| [one["holdout"], one["results"].size] }, "the summary covers every trader, whatever the limit"
      assert_equal %w[holdout selection split], (latest["results"].first["metrics"].keys & %w[selection holdout split]).sort, "both parts are kept with the result"
      assert_raises(Lab::ResearchStore::Unavailable, "screenings are append-only") { @store.with { |db| db.exec("DELETE FROM trading_lab.lead_screening_results") } }
    end
  end

  def test_a_screening_keeps_how_okx_shows_the_trader_and_a_newer_one_replaces_it
    with_database do
      a, b = codes(2)
      picture = "https://static.okx.com/cdn/okex/users/headimages/1/abc"
      screening = run_screening(a => 2, b => 1)
      screening["results"].each { |item| item["avatar_url"] = item["unique_code"] == a ? picture : nil }
      @screens.record(screening)
      rows = @store.with { |db| db.exec("SELECT unique_code, nickname, avatar_url FROM trading_lab.trader_profiles ORDER BY unique_code").to_a }
      assert_equal [[a, picture], [b, nil]].sort, rows.map { |row| row.values_at("unique_code", "avatar_url") }.sort
      assert rows.all? { |row| row["nickname"] }
      renamed = run_screening(a => 2)
      renamed["results"].each { |item| item["nickname"] = "Renamed"; item["avatar_url"] = nil }
      @screens.record(renamed)
      now = @store.with { |db| db.exec_params("SELECT nickname, avatar_url FROM trading_lab.trader_profiles WHERE unique_code = $1", [a]).first }
      assert_equal ["Renamed", nil], now.values_at("nickname", "avatar_url")
    end
  end

  class ScriptedOkx
    attr_reader :calls

    def initialize = @calls = []

    def current_positions(code)
      @calls << code
      { "positions" => [], "complete" => true }
    end
  end

  def test_the_watcher_follows_the_best_of_the_latest_screening_after_its_own_lists
    with_database do
      configured = format("%016X", 900)
      chosen = codes(12)
      @screens.record(run_screening(chosen.to_h { |code| [code, 1] }))
      okx = ScriptedOkx.new
      watcher = Lab::LeadWatcher.new(leaders: [configured], store: Lab::LeadWatchStore.new(@store), okx: okx, interval_seconds: 15,
                                     screened: -> { @screens.chosen(limit: Lab::LeadWatcher::MAX_SCREENED) }, clock: -> { T0 }, log: ->(_) {})
      watcher.cycle
      assert_equal [configured] + @screens.chosen(limit: 10), okx.calls
      failing = Lab::LeadWatcher.new(leaders: [configured], store: Lab::LeadWatchStore.new(@store), okx: okx, interval_seconds: 15,
                                     screened: -> { raise Lab::ResearchStore::Unavailable, "down" }, clock: -> { T0 }, log: ->(_) {})
      assert_equal [configured], failing.targets, "a screening that cannot be read leaves the configured list"
    end
  end

  def test_the_http_view_is_private_and_validated
    with_database do
      app = Lab::HTTPApp.new(token: "test-secret", store: @store)
      call = lambda do |query = "", token = "test-secret"|
        status, _, body = app.call("REQUEST_METHOD" => "GET", "PATH_INFO" => "/v1/screen/leaders", "QUERY_STRING" => query,
                                   "HTTP_AUTHORIZATION" => "Bearer #{token}", "rack.input" => StringIO.new(""))
        [status, JSON.parse(body.join)]
      end
      assert_equal [200, nil], call.call.then { |status, body| [status, body.dig("data", "screening")] }
      a, b = codes(2)
      @screens.record(run_screening(a => 1, b => -1))
      status, body = call.call("limit=1")
      assert_equal [200, [a]], [status, body.dig("data", "screening", "results").map { |item| item["unique_code"] }]
      assert_equal [1, 1, 1], body.dig("data", "screening", "holdout").then { |held| [held.dig("selected", "traders"), held["confirmed"], held.dig("not_selected", "traders")] }
      assert_equal 401, call.call("", "wrong").first
      assert_equal 422, call.call("limit=0").first
      assert_equal 422, call.call("x=1").first
    end
  end
end
