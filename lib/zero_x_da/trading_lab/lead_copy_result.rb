# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "lead_trader_score"

module ZeroXDA
  module TradingLab
    # What copying every opening the watcher saw live would have returned, over all traders at once.
    # Pure, and an aggregate only: it names no trader, contract or price, because the answer may be
    # published. Each copy is priced by LeadTraderScore, so entry and exit are the lab's own quotes.
    #
    # Closed trades alone flatter a trader who keeps his losers open. So a position that is still
    # open counts too, as if it were closed now at the mark price of the last read.
    module LeadCopyResult
      FEE = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
      # Below either of these an average says nothing and is not given.
      MIN_TRADES = 20
      MIN_TRADERS = 5

      module_function

      # `rows` are positions with `unique_code`, `status`, `mark_price`, `last_seen_at` and the keys
      # LeadTraderScore reads. `since` bounds the recent cohort by the time the lab saw the opening.
      def call(rows, now:, since:)
        copies = rows.map { |row| copy(row, now) }
        recent = copies.select { |item| Time.parse(item["entry_observed_at"].to_s) > since }
        by_trader = copies.select { |item| item["status"] == "closed" }.group_by { |item| item["unique_code"] }
        { "returns" => "percent_per_trade_unlevered_equal_stakes", "fee_bps_per_side" => LeadTraderScore::FEE_BPS, "funding" => "not_counted",
          "window" => cohort(recent), "all" => cohort(copies).merge(
            "first_opening" => copies.map { |item| Time.parse(item["entry_observed_at"].to_s) }.min&.utc&.iso8601,
            "trader_verdicts" => by_trader.values.map { |trades| trader_verdict(trades) }.tally.sort.to_h
          ) }
      end

      def copy(row, now)
        return row.merge("unmeasured_reason" => "close_not_confirmed") unless %w[open closed].include?(row["status"])
        if row["status"] == "open"
          seen = LeadTraderScore.parse_time(row["last_seen_at"])
          fresh = seen && now - seen <= LeadTraderScore::MAX_LAG_SECONDS && LeadTraderScore.positive?(row["mark_price"])
          mark = row["mark_price"] if fresh
          row = row.reject { |key, _| key == "exit_observed_at" }
                   .merge("close_price" => mark, "exit_quote" => mark && { "status" => "fresh", "last" => mark })
        end
        row.merge(LeadTraderScore.outcome(row, FEE))
      end

      def cohort(copies)
        measured, rest = copies.partition { |item| item["follower_return"] }
        open, closed = measured.partition { |item| item["status"] == "open" }
        { "openings" => copies.size, "unmeasured" => rest.map { |item| item["unmeasured_reason"] }.tally.sort.to_h,
          "closed" => result(closed), "open" => result(open), "together" => result(measured) }
      end

      def result(copies)
        traders = copies.group_by { |item| item["unique_code"] }
        head = { "trades" => copies.size, "traders" => traders.size }
        return head.merge("verdict" => "too few trades") if copies.size < MIN_TRADES || traders.size < MIN_TRADERS

        returns = copies.map { |item| BigDecimal(item["follower_return"]).to_f }
        mean = returns.sum / returns.size
        reach = 2 * spread(traders.values, mean, copies.size)
        leader = copies.filter_map { |item| item["leader_return"]&.to_f }
        # As many equal traders as the trades are worth: one who made most of them proves only himself.
        effective = copies.size**2 / traders.values.sum { |items| items.size**2 }.to_f
        verdict = if effective < MIN_TRADERS then "too few traders"
                  elsif mean - reach > 0 then "copying earns"
                  elsif mean + reach < 0 then "copying loses"
                  else "within luck"
                  end
        head.merge("effective_traders" => effective.round(1), "wins" => returns.count(&:positive?), "leader" => leader.empty? ? nil : percent(leader.sum / leader.size),
                   "before_fees" => percent(mean + 2 * FEE.to_f), "after_fees" => percent(mean), "reach" => percent(reach),
                   "median" => percent(median(returns)), "worst" => percent(returns.min), "verdict" => verdict)
      end

      # The standard error of the mean when the trades of one trader rise and fall together.
      def spread(groups, mean, count)
        squares = groups.sum { |items| items.sum { |item| item["follower_return"].to_f - mean }**2 }
        Math.sqrt(squares * groups.size / (groups.size - 1)) / count
      end

      def trader_verdict(trades)
        returns = trades.filter_map { |item| item["follower_return"] && BigDecimal(item["follower_return"]) }
        LeadTraderScore.verdict(returns.size, LeadTraderScore.average(returns), LeadTraderScore.wilson_lower(returns.count(&:positive?), returns.size),
                                LeadTraderScore::MIN_TRADES)
      end

      def median(values)
        sorted = values.sort
        (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2
      end

      def percent(value) = (value * 100).round(3)
    end
  end
end
