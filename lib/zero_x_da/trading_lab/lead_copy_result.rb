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
    # published.
    #
    # An opening that could not be copied is known before entry and is left out: hidden, seen late or
    # without a price to enter at. Every other opening is a copy and has to end somewhere, or the
    # result would flatter traders who keep their losers open. A copy ends either
    #   quoted  at the bid or ask the lab kept when it saw a confirmed close, which a follower could have had
    #   marked  at the trader's last mark price, when the position is open, its close was never confirmed
    #           or the lab lost sight of it: an indication, not a price anyone was offered
    module LeadCopyResult
      FEE = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
      # Below either of these an average says nothing and is not given.
      MIN_TRADES = 20
      MIN_TRADERS = 5
      # Traders move together when the market does. So one UTC day of openings counts as one observation.
      MIN_DAYS = 10
      MIN_EFFECTIVE_DAYS = 5
      # The share of copies that must have an end before the result says anything about all of them.
      MIN_COVERAGE = 0.95

      module_function

      # `rows` are positions with `unique_code`, `status`, `mark_price` and the keys LeadTraderScore
      # reads. `since` bounds the recent cohort by the time the lab saw the opening.
      def call(rows, since:)
        copies = rows.map { |row| copy(row) }
        recent = copies.select { |item| Time.parse(item["entry_observed_at"].to_s) > since }
        by_trader = copies.select { |item| item["end"] == "quoted" }.group_by { |item| item["unique_code"] }
        { "returns" => "percent_per_trade_unlevered_equal_stakes", "fee_bps_per_side" => LeadTraderScore::FEE_BPS, "funding" => "not_counted",
          "window" => cohort(recent), "all" => cohort(copies).merge(
            "first_opening" => copies.map { |item| Time.parse(item["entry_observed_at"].to_s) }.min&.utc&.iso8601,
            "trader_verdicts" => by_trader.values.map { |trades| trader_verdict(trades) }.tally.sort.to_h
          ) }
      end

      # The row with how it ended (`end`) and its returns, or with why it was no copy (`refused`).
      def copy(row)
        refused = refusal(row)
        return row.merge("refused" => refused) if refused

        quoted = row["status"] == "closed" && directional?(row, "exit") ? LeadTraderScore.outcome(row, FEE) : {}
        return row.merge(quoted, "end" => "quoted") if quoted["follower_return"]
        return row.merge("end" => "unknown") unless LeadTraderScore.positive?(row["mark_price"])

        row.merge(marked(row), "end" => "marked")
      end

      # Why a follower would not have entered, or nil. All of it was known at the opening.
      def refusal(row)
        if !%w[long short].include?(row["side"]) then "unknown_side"
        elsif LeadTraderScore.late?(row, "entry_observed_at", "exchange_opened_at") then "late_entry"
        elsif !LeadTraderScore.usable?(row["entry_quote"]) || !directional?(row, "entry") then "no_entry_quote"
        end
      end

      def marked(row)
        direction = row["side"] == "long" ? 1 : -1
        mark = BigDecimal(row["mark_price"].to_s)
        entry = BigDecimal(row["entry_quote"].fetch(direction.positive? ? "ask" : "bid").to_s)
        leader = direction * (mark / BigDecimal(row["open_price"].to_s) - 1) if LeadTraderScore.positive?(row["open_price"])
        { "follower_return" => LeadTraderScore.decimal(direction * (mark / entry - 1) - 2 * FEE, 6),
          "leader_return" => leader && LeadTraderScore.decimal(leader, 6) }
      end

      # Whether the quote has the side of the book a follower would cross.
      def directional?(row, end_name)
        side = (row["side"] == "long") == (end_name == "entry") ? "ask" : "bid"
        LeadTraderScore.positive?(row.dig("#{end_name}_quote", side))
      end

      def cohort(copies)
        refused, taken = copies.partition { |item| item["refused"] }
        ends = %w[quoted marked unknown].to_h { |name| [name, taken.select { |item| item["end"] == name }] }
        { "openings" => copies.size, "not_copyable" => refused.map { |item| item["refused"] }.tally.sort.to_h, "unknown_end" => ends["unknown"].size,
          "quoted" => result(ends["quoted"], of: taken.count { |item| item["status"] != "open" }),
          "marked" => result(ends["marked"]),
          "together" => result(ends["quoted"] + ends["marked"], of: taken.size) }
      end

      # `of` is how many copies the result speaks for. Without it there is no verdict.
      def result(copies, of: nil)
        traders = copies.group_by { |item| item["unique_code"] }
        days = copies.group_by { |item| Time.parse(item["entry_observed_at"].to_s).to_i / 86_400 }
        head = { "trades" => copies.size, "of" => of, "traders" => traders.size, "days" => days.size }.compact
        return head.merge("verdict" => of && "too few trades").compact if copies.size < MIN_TRADES || traders.size < MIN_TRADERS

        returns = copies.map { |item| item["follower_return"].to_f }
        mean = returns.sum / returns.size
        leader = copies.filter_map { |item| item["leader_return"]&.to_f }
        enough_days = days.size >= MIN_DAYS && effective(days) >= MIN_EFFECTIVE_DAYS
        reach = 2 * (spread(traders.values, mean, copies.size) + spread(days.values, mean, copies.size)) if enough_days
        verdict = of && if copies.size < MIN_COVERAGE * of then "insufficient coverage"
                        elsif effective(traders) < MIN_TRADERS then "too few traders"
                        elsif reach.nil? then "too few days"
                        else sign(returns, mean, reach, of - copies.size)
                        end
        head.merge("effective_traders" => effective(traders).round(1), "wins" => returns.count(&:positive?),
                   "leader" => leader.empty? ? nil : percent(leader.sum / leader.size),
                   "before_fees" => percent(mean + 2 * FEE.to_f), "after_fees" => percent(mean), "reach" => reach && percent(reach),
                   "median" => percent(median(returns)), "worst" => percent(returns.min), "verdict" => verdict).compact
      end

      # The missing copies must not be able to turn the sign. Against a gain each counts as a return
      # that only a tenth of the known ones fall below, against a loss as one that a tenth exceed.
      def sign(returns, mean, reach, missing)
        sorted = returns.sort
        tenth = (sorted.size - 1) / 10
        with = ->(value) { (mean * returns.size + value * missing) / (returns.size + missing) }
        if with.call(sorted[tenth]) - reach > 0 then "indicative gain"
        elsif with.call(sorted[-1 - tenth]) + reach < 0 then "indicative loss"
        else "within luck"
        end
      end

      # As many equal groups as these are worth: one that made most of the trades proves only itself.
      def effective(groups)
        sizes = groups.values.map(&:size)
        sizes.sum**2 / sizes.sum { |size| size**2 }.to_f
      end

      # The standard error of the mean when the trades of one group rise and fall together.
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
