# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"

module ZeroXDA
  module TradingLab
    # How successful a lead trader is for the person who follows him: not his own record, but what
    # acting on the lab's news of his trades would have returned. Pure: it reads trades the watcher
    # saw open live and OKX confirmed closed, and decides nothing about who is told.
    #
    # A follower enters at the OKX quote of the moment the lab saw the opening (the ask for a long,
    # the bid for a short) and leaves at the quote of the moment the lab saw the position gone, and
    # pays a taker fee on both sides. Returns are per trade, unlevered and on equal stakes, so a
    # trader's leverage never inflates them and they can be compared from one trader to the next.
    # A trade without a fresh quote at either end is unmeasured; nothing is filled in. So is a trade
    # the lab saw too late to act on: the quote is the lab's, so it stands for what a follower could
    # have had only if the lab looked within MAX_LAG_SECONDS of OKX's own time for that end. A read
    # taken days after the fact would otherwise score the price drift between two reads.
    #
    # The verdict is deliberately slow. A hit rate is judged by its 95% Wilson lower bound, not by
    # itself, so a lucky handful of trades cannot earn "rarely misses", and a trader the follower
    # loses money on is "not copyable" however often he wins.
    module LeadTraderScore
      # OKX's base taker fee for perpetual swaps, per side.
      FEE_BPS = 5
      # How long after OKX's open (or close) time the lab may have seen it for its quote to count,
      # the same limit the opening policy applies.
      MAX_LAG_SECONDS = 600
      MIN_TRADES = 20
      # The hit rate a trader's lower bound must reach to be called one who rarely misses.
      RARELY_MISSES = BigDecimal("0.6")
      Z = 1.96
      RECENT = 10
      VERDICTS = %w[insufficient_data not_copyable mixed rarely_misses].freeze

      module_function

      # `trades` are hashes with `side`, `open_price`, `close_price` (the leader's), `entry_quote` and
      # `exit_quote` ({"status", "bid", "ask", "last"} or nil), oldest close first. Returns the trades
      # with their results and the aggregate.
      def score(trades, fee_bps: FEE_BPS, min_trades: MIN_TRADES)
        fee = BigDecimal(fee_bps.to_s) / 10_000
        results = trades.map { |trade| trade.merge(outcome(trade, fee)) }
        measured = results.select { |trade| trade["follower_return"] }
        follower = measured.map { |trade| BigDecimal(trade["follower_return"]) }
        leader = measured.filter_map { |trade| trade["leader_return"] && BigDecimal(trade["leader_return"]) }
        wins = follower.count(&:positive?)
        lower = wilson_lower(wins, follower.size)
        follower_avg = average(follower)
        leader_avg = average(leader)
        {
          "verdict" => verdict(follower.size, follower_avg, lower, min_trades),
          "method" => { "entry" => "okx_quote_at_lab_observation", "exit" => "okx_quote_at_lab_disappearance", "fee_bps_per_side" => fee_bps,
                        "returns" => "per_trade_unlevered_equal_stakes", "min_trades" => min_trades, "rarely_misses_lower_bound" => RARELY_MISSES.to_s("F") },
          "trades_closed" => results.size,
          "trades_measured" => measured.size,
          "unmeasured" => results.reject { |trade| trade["follower_return"] }.group_by { |trade| trade["unmeasured_reason"] }.transform_values(&:size),
          "follower" => {
            "wins" => wins, "losses" => follower.size - wins,
            "hit_rate" => follower.empty? ? nil : decimal(BigDecimal(wins) / follower.size, 4),
            "hit_rate_lower_bound" => lower && decimal(lower, 4),
            "average_return" => follower_avg && decimal(follower_avg, 6),
            "total_return" => follower.empty? ? nil : decimal(follower.sum, 6),
            "worst_losing_streak" => losing_streak(follower),
            "max_drawdown" => follower.empty? ? nil : decimal(drawdown(follower), 6)
          },
          "leader" => {
            "average_return" => leader_avg && decimal(leader_avg, 6),
            "hit_rate" => leader.empty? ? nil : decimal(BigDecimal(leader.count(&:positive?)) / leader.size, 4)
          },
          # The share of the leader's average return the follower keeps after lag and costs; only
          # meaningful while the leader himself makes money.
          "capture" => follower_avg && leader_avg&.positive? ? decimal(follower_avg / leader_avg, 4) : nil,
          "recent_trades" => results.last(RECENT).reverse
        }
      end

      # What a person is told about the trader next to a notification: the verdict and the numbers
      # it rests on, nothing per trade.
      def summary(score)
        follower = score.fetch("follower")
        { "verdict" => score.fetch("verdict"), "trades_measured" => score.fetch("trades_measured"),
          "min_trades" => score.dig("method", "min_trades"), "hit_rate" => follower["hit_rate"],
          "hit_rate_lower_bound" => follower["hit_rate_lower_bound"], "average_return" => follower["average_return"] }
      end

      def outcome(trade, fee)
        direction = { "long" => 1, "short" => -1 }[trade["side"]]
        leader = if direction && positive?(trade["open_price"]) && positive?(trade["close_price"])
                   direction * (BigDecimal(trade["close_price"]) / BigDecimal(trade["open_price"]) - 1)
                 end
        reason = if direction.nil? then "unknown_side"
                 elsif late?(trade, "entry_observed_at", "exchange_opened_at") then "late_entry"
                 elsif late?(trade, "exit_observed_at", "exchange_closed_at") then "late_exit"
                 elsif !usable?(trade["entry_quote"]) then "no_entry_quote"
                 elsif !usable?(trade["exit_quote"]) then "no_exit_quote"
                 end
        follower = nil
        unless reason
          entry = price(trade["entry_quote"], direction.positive? ? "ask" : "bid")
          exit = price(trade["exit_quote"], direction.positive? ? "bid" : "ask")
          follower = direction * (exit / entry - 1) - 2 * fee
        end
        { "leader_return" => leader && decimal(leader, 6), "follower_return" => follower && decimal(follower, 6), "unmeasured_reason" => reason }
      end

      def verdict(count, average, lower, min_trades)
        return "insufficient_data" if count < min_trades
        return "not_copyable" unless average.positive?
        lower >= RARELY_MISSES ? "rarely_misses" : "mixed"
      end

      # Only a fresh quote is a price a follower could have had at that moment.
      # A trade that carries the lab's observation time must also carry OKX's time for it, and the two
      # must be close; one that carries no observation time (a bare price pair) is not judged.
      def late?(trade, observed_key, exchange_key)
        return false unless trade.key?(observed_key)
        observed = parse_time(trade[observed_key])
        exchanged = parse_time(trade[exchange_key])
        observed.nil? || exchanged.nil? || observed - exchanged > MAX_LAG_SECONDS
      end

      def parse_time(value)
        value && Time.parse(value.to_s)
      rescue ArgumentError
        nil
      end

      def usable?(quote)
        quote.is_a?(Hash) && quote["status"] == "fresh" && positive?(quote["last"])
      end

      # The side of the book a taker crosses, or the last trade when that side was empty.
      def price(quote, side)
        BigDecimal(positive?(quote[side]) ? quote[side] : quote["last"])
      end

      def positive?(value)
        !value.nil? && BigDecimal(value.to_s).positive?
      end

      def wilson_lower(wins, count)
        return nil if count.zero?
        p = wins.to_f / count
        centre = p + Z**2 / (2 * count)
        margin = Z * Math.sqrt((p * (1 - p) + Z**2 / (4 * count)) / count)
        BigDecimal(((centre - margin) / (1 + Z**2 / count)).to_s)
      end

      def average(values)
        values.empty? ? nil : values.sum / values.size
      end

      def losing_streak(values)
        values.chunk_while { |a, b| !a.positive? && !b.positive? }.select { |run| !run.first.positive? }.map(&:size).max || 0
      end

      # The deepest fall of the running sum of returns from its previous peak (0 when it never fell).
      def drawdown(values)
        peak = BigDecimal("0")
        total = BigDecimal("0")
        deepest = BigDecimal("0")
        values.each do |value|
          total += value
          peak = total if total > peak
          deepest = [deepest, peak - total].max
        end
        deepest
      end

      def decimal(value, digits)
        value.round(digits).to_s("F")
      end
    end
  end
end
