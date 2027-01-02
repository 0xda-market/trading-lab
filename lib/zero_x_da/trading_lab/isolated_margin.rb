# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require_relative "lead_copy_result"
require_relative "okx_mark_history"

module ZeroXDA
  module TradingLab
    # What a copy goes through as isolated margin, from OKX's history: the funding it receives and when,
    # if ever, its margin is gone. A copy is an item of LeadCopyResult with #path merged in. Raises
    # OkxMarkHistory::Missing where OKX does not say.
    class IsolatedMargin
      FEE = LeadCopyResult::FEE
      HOUR = OkxMarkHistory::HOUR
      MINUTE = OkxMarkHistory::MINUTE
      INSTRUMENT = /\A[A-Z0-9]+-USD[TC]-SWAP\z/

      def initialize(history)
        @history = history
      end

      def self.supported?(item) = INSTRUMENT.match?(item["instrument"].to_s)

      def self.path(item, seconds)
        from = (item["entered"].to_r * 1000).to_i
        { sign: item["side"] == "long" ? 1 : -1, entry: BigDecimal(item["entry_quote"].fetch(LeadCopyResult.side(item, "entry")).to_s),
          from: from, to: from + (seconds.to_r * 1000).to_i }
      end

      # Reads each contract once for all of its copies.
      def load(items, snapshot: nil)
        items.group_by { |item| item["instrument"] }.each do |name, same|
          last = same.map { |item| item[:to] }.max
          # Candle queries exclude their upper bound. The bank also needs the snapshot's opening mark.
          last += 1 if last == snapshot && (last % HOUR).zero?
          @history.load(name, same.map { |item| item[:from] }.min, last)
        end
      end

      # What the follower received at each settlement while in, as a share of the notional at entry.
      def funding(item)
        hours = @history.hours(item["instrument"])
        @history.funding(item["instrument"], item[:from], item[:to]).select { |at, _| at > item[:from] && at < item[:to] }.to_h do |at, rate|
          candle = hours[at / HOUR * HOUR] || raise(OkxMarkHistory::Missing)
          [at, -item[:sign] * rate * candle[:open] / item[:entry]]
        end
      end

      # When the mark price first left less margin than OKX requires: [the end of that candle, true], or
      # nil. An hour the follower was in only in part is read by the minute before it counts. When only a
      # minute he was in in part went that far, nobody can say: [the end of the minute, false].
      def liquidated_at(item, times, payments, conservative: false)
        hours = @history.hours(item["instrument"])
        doubt = nil
        (item[:from] / HOUR * HOUR...item[:to]).step(HOUR) do |hour|
          candle = hours[hour] || raise(OkxMarkHistory::Missing)
          received = payments.sum { |at, value| at <= hour ? value : 0 }
          next unless short?(item, times, candle, received)
          return [hour + HOUR, true] if hour >= item[:from] && hour + HOUR <= item[:to]

          minutes = @history.minutes(item["instrument"], hour)
          first = [item[:from] / MINUTE * MINUTE, hour].max
          last = [item[:to], hour + HOUR].min
          (first...last).step(MINUTE) do |at|
            next unless short?(item, times, minutes[at] || raise(OkxMarkHistory::Missing), received)
            return [at + MINUTE, true] if at >= item[:from] && at + MINUTE <= item[:to]

            # An edge extreme may fall outside the holding. A later full candle can still prove liquidation.
            doubt ||= [[at + MINUTE, item[:to]].min, false]
            return doubt if conservative
          end
        end
        doubt
      end

      private

      def short?(item, times, candle, received)
        price = (item[:sign] == 1 ? candle[:low] : candle[:high]) / item[:entry]
        margin = 1 + times * (item[:sign] * (price - 1) + received)
        margin <= times * price * (@history.maintenance(item["instrument"]) + FEE)
      end
    end
  end
end
