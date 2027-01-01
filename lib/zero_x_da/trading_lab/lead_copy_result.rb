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
    # result would flatter traders who keep their losers open. A copy is either
    #   quoted     left at the bid or ask the lab kept when it saw the position gone, however late that was:
    #              a follower who acts on the lab's news had no other price
    #   estimated  closed while nobody was reading the trader; see LeadCopyLateEnds
    #   marked     still open, at the mark price of a read made just now: a valuation, not an exit
    #   unknown    neither. Nothing is assumed about it; the verdict says what it would take to undo it
    module LeadCopyResult
      FEE = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
      # Below either of these an average says nothing and is not given.
      MIN_TRADES = 20
      MIN_TRADERS = 5
      # Traders move together when the market does, for as long as they hold. So the record is cut into
      # periods longer than nine holdings in ten, and one period of openings is one observation.
      MIN_PERIODS = 10
      MIN_EFFECTIVE_PERIODS = 5
      DAY = 86_400
      # What is said of each kind of end; the rest only of all of them together.
      PART = %w[trades traders wins leader after_fees median worst].freeze

      module_function

      # `rows` are positions with `unique_code`, `status`, `mark_price`, `last_seen_at` and the keys
      # LeadTraderScore reads. `since` bounds the recent cohort by the time the lab saw the opening.
      def call(rows, now:, since:)
        copies = rows.map { |row| copy(row, now) }
        recent = copies.select { |item| item["entered"] > since }
        by_trader = copies.select { |item| item["end"] == "quoted" }.group_by { |item| item["unique_code"] }
        { "returns" => "percent_per_trade_unlevered_equal_stakes", "fee_bps_per_side" => LeadTraderScore::FEE_BPS, "funding" => "not_counted",
          "window" => cohort(recent), "all" => cohort(copies).merge(
            "first_opening" => copies.map { |item| item["entered"] }.min&.utc&.iso8601,
            "trader_verdicts" => by_trader.values.map { |trades| trader_verdict(trades) }.tally.sort.to_h
          ) }
      end

      # The row with how it ended (`end`) and its returns, or with why it was no copy (`refused`).
      def copy(row, now)
        row = row.merge("entered" => Time.parse(row["entry_observed_at"].to_s))
        refused = refusal(row)
        return row.merge("refused" => refused) if refused

        if row["status"] == "open"
          seen = LeadTraderScore.parse_time(row["last_seen_at"])
          fresh = seen && (now - seen).between?(0, LeadTraderScore::MAX_LAG_SECONDS) && LeadTraderScore.positive?(row["mark_price"])
          return row.merge("end" => "unknown") unless fresh
          mark = row["mark_price"]
          row.merge(returns(row, mark, mark), "end" => "marked", "held" => (row["late_mark"] ? seen : now) - row["entered"])
        else
          left = LeadTraderScore.parse_time(row["exit_observed_at"])
          usable = left && left.between?(row["entered"], now) && LeadTraderScore.usable?(row["exit_quote"]) && directional?(row, "exit")
          return row.merge("end" => "unknown") unless usable
          row.merge(returns(row, row["exit_quote"].fetch(side(row, "exit")), row["close_price"]), "end" => row["late_end"] ? "estimated" : "quoted", "held" => left - row["entered"])
        end
      end

      # Why a follower would not have entered, or nil. All of it was known at the opening.
      def refusal(row)
        if !%w[long short].include?(row["side"]) then "unknown_side"
        elsif LeadTraderScore.late?(row, "entry_observed_at", "exchange_opened_at") then "late_entry"
        elsif !LeadTraderScore.usable?(row["entry_quote"]) || !directional?(row, "entry") then "no_entry_quote"
        end
      end

      # What the copy and the leader made, leaving at these prices.
      def returns(row, exit, leader_exit)
        direction = row["side"] == "long" ? 1 : -1
        entry = BigDecimal(row["entry_quote"].fetch(side(row, "entry")).to_s)
        leader = if LeadTraderScore.positive?(row["open_price"]) && LeadTraderScore.positive?(leader_exit)
                   direction * (BigDecimal(leader_exit.to_s) / BigDecimal(row["open_price"].to_s) - 1)
                 end
        { "follower_return" => LeadTraderScore.decimal(direction * (BigDecimal(exit.to_s) / entry - 1) - 2 * FEE, 6),
          "leader_return" => leader && LeadTraderScore.decimal(leader, 6) }
      end

      # The side of the book a follower would cross.
      def side(row, end_name)
        (row["side"] == "long") == (end_name == "entry") ? "ask" : "bid"
      end

      def directional?(row, end_name)
        LeadTraderScore.positive?(row.dig("#{end_name}_quote", side(row, end_name)))
      end

      def cohort(copies)
        refused, taken = copies.partition { |item| item["refused"] }
        ends = %w[quoted estimated marked unknown].to_h { |name| [name, taken.select { |item| item["end"] == name }] }
        still_open = ends["unknown"].count { |item| item["status"] == "open" }
        { "openings" => copies.size, "not_copyable" => refused.map { |item| item["refused"] }.tally.sort.to_h,
          "unknown" => { "open_out_of_sight" => still_open, "gone_without_quote" => ends["unknown"].size - still_open },
          **%w[quoted estimated marked].to_h { |name| [name, result(ends[name]).slice(*PART)] },
          "together" => result(ends["quoted"] + ends["estimated"] + ends["marked"], unknown: ends["unknown"].size) }
      end

      # Only a result that accounts for every copy (`unknown` is given) gets a verdict.
      def result(copies, unknown: nil)
        traders = copies.group_by { |item| item["unique_code"] }
        head = { "trades" => copies.size, "traders" => traders.size }
        return head.merge("verdict" => unknown && "too few trades").compact if copies.size < MIN_TRADES || traders.size < MIN_TRADERS

        returns = copies.map { |item| item["follower_return"].to_f }
        mean = returns.sum / returns.size
        leader = copies.filter_map { |item| item["leader_return"]&.to_f }
        length = period_days(copies)
        periods = copies.group_by { |item| item["entered"].to_i / (length * DAY) }
        reach = 2 * (spread(traders.values, mean, copies.size) + spread(periods.values, mean, copies.size)) if effective(periods) >= MIN_EFFECTIVE_PERIODS
        conclusion = if unknown.nil? then {}
                     elsif effective(traders) < MIN_TRADERS then { "verdict" => "too few traders" }
                     elsif reach.nil? || periods.size < MIN_PERIODS then { "verdict" => "too few periods" }
                     else conclude(mean, reach, copies.size, unknown)
                     end
        head.merge("effective_traders" => effective(traders).round(1), "period_days" => length, "periods" => periods.size, "wins" => returns.count(&:positive?),
                   "leader" => leader.empty? ? nil : percent(leader.sum / leader.size),
                   "before_fees" => percent(mean + 2 * FEE.to_f), "after_fees" => percent(mean), "reach" => reach && percent(reach),
                   "median" => percent(median(returns)), "worst" => percent(returns.min)).compact.merge(conclusion)
      end

      # A sign, and with unknown copies also the average return they would need to bring it back
      # within the reach. That is arithmetic, not a guess about them.
      def conclude(mean, reach, known, unknown)
        return { "verdict" => "within luck" } if mean.abs <= reach

        gain = mean.positive?
        return { "verdict" => gain ? "indicative gain" : "indicative loss" } if unknown.zero?

        undone = ((gain ? reach : -reach) * (known + unknown) - mean * known) / unknown
        { "verdict" => gain ? "conditional gain" : "conditional loss", "undone_if_unknown_average" => percent(undone) }
      end

      # Whole days that nine holdings in ten fit in.
      def period_days(copies)
        held = copies.map { |item| item["held"] }.sort
        [(held[(held.size * 0.9).ceil - 1] / DAY.to_f).ceil, 1].max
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
