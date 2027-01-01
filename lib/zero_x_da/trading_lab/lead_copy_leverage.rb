# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require_relative "lead_copy_result"
require_relative "okx_mark_history"

module ZeroXDA
  module TradingLab
    # The copies of LeadCopyResult again, each as one fixed stake of isolated margin: unlevered, at 3x
    # and at the leverage the trader opened with. The same copies at every leverage, so only leverage
    # differs. Returns are percents of the stake, and a stake can lose no more than itself and its
    # entry fee. The follower adds no margin, whatever the trader does.
    #
    # An aggregate only, like LeadCopyResult: no trader, contract or price.
    class LeadCopyLeverage
      # Above it a move of under five percent closes the position; such a trader is not copied
      # (FollowPlan refuses him too).
      MAX_LEVERAGE = 20
      FEE = LeadCopyResult::FEE
      HOUR = OkxMarkHistory::HOUR
      MINUTE = OkxMarkHistory::MINUTE
      INSTRUMENT = /\A[A-Z0-9]+-USD[TC]-SWAP\z/
      LEVELS = { "1x" => 1, "3x" => 3, "trader" => nil }.freeze

      # The same at every leverage, so said once.
      SHARED = %w[trades traders effective_traders period_days periods].freeze

      def initialize(history)
        @history = history
      end

      def call(rows, now:)
        taken = rows.map { |row| LeadCopyResult.copy(row, now) }.reject { |item| item["refused"] }
        known, rest = taken.partition { |item| LeadTraderScore.positive?(item["opening_leverage"]) }
        allowed, above = known.partition { |item| leverage(item) <= MAX_LEVERAGE }
        ended, unknown = allowed.partition { |item| item["end"] != "unknown" }
        paths = ended.select { |item| INSTRUMENT.match?(item["instrument"].to_s) }.map { |item| item.merge(path(item)) }
        paths.group_by { |item| item["instrument"] }.each { |name, items| @history.load(name, items.map { |item| item[:from] }.min, items.map { |item| item[:to] }.max) }
        measured = paths.filter_map { |item| measure(item) }
        without_end = unknown.size + ended.size - measured.size
        levels = LEVELS.to_h { |name, _| [name, level(measured, name, without_end)] }
        levers = measured.map { |item| leverage(item) }.sort
        { "returns" => "percent_of_stake_isolated_margin", "funding" => "counted", "max_leverage" => MAX_LEVERAGE,
          "left_out" => { "leverage_unknown" => rest.size, "leverage_above_max" => above.size },
          "unknown" => { "no_end" => unknown.size, "no_history" => ended.size - measured.size },
          "trader_leverage_median" => levers.empty? ? nil : levers[(levers.size - 1) / 2].to_f,
          **levels.fetch("1x").slice(*SHARED), "levels" => levels.transform_values { |values| values.except(*SHARED) } }
      end

      private

      def leverage(item) = BigDecimal(item["opening_leverage"].to_s)

      def path(item)
        from = (item["entered"].to_r * 1000).to_i
        { sign: item["side"] == "long" ? 1 : -1, entry: BigDecimal(item["entry_quote"].fetch(LeadCopyResult.side(item, "entry")).to_s),
          from: from, to: from + (item["held"].to_r * 1000).to_i }
      end

      # Every leverage of one copy, or nil when OKX no longer serves what it went through.
      def measure(item)
        payments = funding(item)
        move = BigDecimal(item["follower_return"]) + payments.values.sum
        item.merge("outcomes" => LEVELS.to_h do |name, fixed|
          times = fixed || leverage(item)
          floor = -1 - times * FEE
          free = times * move
          gone = liquidated?(item, times, payments)
          [name, { "return" => gone ? floor : [free, floor].max, "free" => free, "liquidated" => gone }]
        end)
      rescue OkxMarkHistory::Missing
        nil
      end

      # What the follower received at each settlement while in, as a share of the notional at entry.
      def funding(item)
        hours = @history.hours(item["instrument"])
        @history.funding(item["instrument"], item[:from], item[:to]).select { |at, _| at > item[:from] && at < item[:to] }.to_h do |at, rate|
          candle = hours[at / HOUR * HOUR] || raise(OkxMarkHistory::Missing)
          [at, -item[:sign] * rate * candle[:open] / item[:entry]]
        end
      end

      # Whether the mark price ever left less margin than OKX requires. An hour the follower was in only
      # in part is read by the minute before it counts.
      def liquidated?(item, times, payments)
        hours = @history.hours(item["instrument"])
        uncertain = false
        (item[:from] / HOUR * HOUR...item[:to]).step(HOUR) do |hour|
          candle = hours[hour] || raise(OkxMarkHistory::Missing)
          received = payments.sum { |at, value| at <= hour ? value : 0 }
          next unless short?(item, times, candle, received)
          return true if hour >= item[:from] && hour + HOUR <= item[:to]

          minutes = @history.minutes(item["instrument"], hour)
          first = [item[:from] / MINUTE * MINUTE, hour].max
          last = [item[:to], hour + HOUR].min
          (first...last).step(MINUTE) do |at|
            next unless short?(item, times, minutes[at] || raise(OkxMarkHistory::Missing), received)
            return true if at >= item[:from] && at + MINUTE <= item[:to]

            # An edge extreme may fall outside the holding. A later full candle can still prove liquidation.
            uncertain = true
          end
        end
        raise OkxMarkHistory::Missing if uncertain

        false
      end

      def short?(item, times, candle, received)
        price = (item[:sign] == 1 ? candle[:low] : candle[:high]) / item[:entry]
        margin = 1 + times * (item[:sign] * (price - 1) + received)
        margin <= times * price * (@history.maintenance(item["instrument"]) + FEE)
      end

      # `without_liquidation` is the average had the same stakes been free to go below zero and come
      # back: what is above it was saved by the limit of the stake, what is below was lost to it.
      def level(measured, name, unknown)
        items = measured.map { |item| item.merge("follower_return" => item["outcomes"][name]["return"]) }
        result = LeadCopyResult.result(items, unknown: unknown).except("leader", "before_fees")
        return result unless result["after_fees"]

        gone = measured.select { |item| item["outcomes"][name]["liquidated"] }
        result.merge("without_liquidation" => LeadCopyResult.percent((measured.sum { |item| item["outcomes"][name]["free"] } / measured.size).to_f),
                     "liquidated" => gone.size, "liquidated_but_ended_in_plus" => gone.count { |item| item["outcomes"][name]["free"].positive? })
      end
    end
  end
end
