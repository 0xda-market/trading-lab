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
    # published. Closed copies use directional quotes; open copies are indicative marks only.
    module LeadCopyResult
      FEE = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
      # Below either of these an average says nothing and is not given.
      MIN_TRADES = 20
      MIN_TRADERS = 5
      MIN_EPISODES = 10
      EPISODE_GAP = 86_400 # Merge exposure intervals separated by less than one UTC day.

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
          # Validate the historical entry with the existing score rules, without a fabricated exit book.
          entry_only = row.reject { |key, _| key == "exit_observed_at" }.merge("exit_quote" => nil, "close_price" => nil)
          checked = LeadTraderScore.outcome(entry_only, FEE)
          return row.merge(checked) unless checked["unmeasured_reason"] == "no_exit_quote"
          return row.merge("unmeasured_reason" => "no_entry_side") unless directional?(row, "entry")
          seen = LeadTraderScore.parse_time(row["last_seen_at"])
          unless seen && (now - seen).between?(0, LeadTraderScore::MAX_LAG_SECONDS) && LeadTraderScore.positive?(row["mark_price"])
            return row.merge("unmeasured_reason" => "no_exit_quote")
          end

          direction = row["side"] == "long" ? 1 : -1
          mark = BigDecimal(row["mark_price"].to_s)
          entry = BigDecimal(row["entry_quote"].fetch(direction.positive? ? "ask" : "bid").to_s)
          follower = direction * (mark / entry - 1) - 2 * FEE
          leader = direction * (mark / BigDecimal(row["open_price"].to_s) - 1) if LeadTraderScore.positive?(row["open_price"])
          return row.merge("follower_return" => LeadTraderScore.decimal(follower, 6),
                           "leader_return" => leader && LeadTraderScore.decimal(leader, 6), "unmeasured_reason" => nil)
        end

        checked = LeadTraderScore.outcome(row, FEE)
        return row.merge(checked) unless checked["follower_return"]
        return row.merge("unmeasured_reason" => "no_entry_side") unless directional?(row, "entry")
        return row.merge("unmeasured_reason" => "no_exit_side") unless directional?(row, "exit")
        start, finish = %w[entry_observed_at exit_observed_at].map { |key| LeadTraderScore.parse_time(row[key]) }
        opened, closed = %w[exchange_opened_at exchange_closed_at].map { |key| LeadTraderScore.parse_time(row[key]) }
        return row.merge("unmeasured_reason" => "invalid_exposure_time") unless start && finish && opened && closed &&
                                                                             opened <= start && start <= closed && closed <= finish && finish <= now
        row.merge(checked)
      end

      def directional?(row, end_name)
        side = (row["side"] == "long") == (end_name == "entry") ? "ask" : "bid"
        LeadTraderScore.positive?(row.dig("#{end_name}_quote", side))
      end

      def cohort(copies)
        measured, rest = copies.partition { |item| item["follower_return"] }
        open, closed = measured.partition { |item| item["status"] == "open" }
        open_count = copies.count { |item| item["status"] == "open" }
        closed_count = copies.count { |item| item["status"] == "closed" }
        # An unconditional conclusion needs every opening resolved and executable. A marked
        # alternative remains useful, but neither closed-only nor mixed values prove the cohort.
        limitation = if rest.any? then "insufficient coverage"
                     elsif open.any? then "indicative marks"
                     end
        { "openings" => copies.size, "unmeasured" => rest.map { |item| item["unmeasured_reason"] }.tally.sort.to_h,
          "closed" => result(closed, eligible: closed_count, limitation: limitation),
          "open" => result(open, eligible: open_count, limitation: "indicative marks"),
          "together" => result(measured, eligible: copies.size, limitation: limitation) }
      end

      def result(copies, eligible:, limitation:)
        traders = copies.group_by { |item| item["unique_code"] }
        head = { "trades" => copies.size, "eligible" => eligible, "traders" => traders.size }
        return head.merge("verdict" => "too few trades") if copies.size < MIN_TRADES || traders.size < MIN_TRADERS

        returns = copies.map { |item| BigDecimal(item["follower_return"]).to_f }
        mean = returns.sum / returns.size
        leader = copies.filter_map { |item| item["leader_return"]&.to_f }
        effective = copies.size**2 / traders.values.sum { |items| items.size**2 }.to_f
        # Group simultaneous and nearby exposure across every trader and instrument. Long-held
        # positions can link otherwise separate days. Never pretend IDs are independent samples.
        blocks = episodes(copies)
        effective_blocks = blocks.empty? ? 0 : copies.size**2 / blocks.sum { |items| items.size**2 }.to_f
        reach = if blocks.size >= MIN_EPISODES && effective_blocks >= MIN_TRADERS
                  2 * (spread(traders.values, mean, copies.size) + spread(blocks, mean, copies.size))
                end
        verdict = if limitation then limitation
                  elsif effective < MIN_TRADERS then "too few traders"
                  elsif reach.nil? then "too few episodes"
                  elsif mean - reach > 0 then "indicative gain"
                  elsif mean + reach < 0 then "indicative loss"
                  else "within luck"
                  end
        head.merge("effective_traders" => effective.round(1), "episodes" => blocks.size, "wins" => returns.count(&:positive?),
                   "leader" => leader.empty? ? nil : percent(leader.sum / leader.size),
                   "before_fees" => percent(mean + 2 * FEE.to_f), "after_fees" => percent(mean), "reach" => reach && percent(reach),
                   "median" => percent(median(returns)), "worst" => percent(returns.min), "verdict" => verdict)
      end

      # Connected exposure intervals, merging overlaps and adjacent periods less than one day apart.
      # This is a conservative screening heuristic, not a proof of statistical independence.
      def episodes(copies)
        return [] if copies.any? { |item| item["status"] != "closed" }
        ordered = copies.sort_by { |item| Time.parse(item["entry_observed_at"]) }
        groups = []
        finish = nil
        ordered.each do |item|
          start, ending = %w[entry_observed_at exit_observed_at].map { |key| Time.parse(item[key]) }
          groups << [] if finish.nil? || start - finish >= EPISODE_GAP
          groups.last << item
          finish = finish ? [finish, ending].max : ending
        end
        groups
      end

      # Cluster standard error, descriptive only. Trader and episode reaches are added
      # conservatively; neither clustering can establish independence of true market regimes.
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
