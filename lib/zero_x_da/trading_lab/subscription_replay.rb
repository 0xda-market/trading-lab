# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "lead_trader_score"
require "time"

module ZeroXDA
  module TradingLab
    # Historical replay of confirmed round trips. Open allocations stay at cost until exit.
    class SubscriptionReplay
      def self.frames(trades, budget, from, to, uniform: false)
        cash = BigDecimal(budget)
        stake = cash / 10
        leader_cash = cash
        leader_positions = {}
        leader_closed = leader_skipped = 0
        held = Hash.new(0)
        positions = {}
        closed = skipped = 0
        skipped_reasons = Hash.new(0)
        last_close = nil
        fee = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
        events = trades.flat_map do |trade|
          entry = Time.parse(trade.fetch("entry_observed_at"))
          exit_at = Time.parse(trade.fetch("exit_observed_at"))
          next [] unless entry >= from && exit_at <= to && exit_at > entry
          outcome = LeadTraderScore.outcome(trade, fee)
          result = outcome["follower_return"]
          leader_result = outcome["leader_return"] && BigDecimal(outcome["leader_return"]) - 2 * fee
          [[entry, 1, trade, result, outcome["unmeasured_reason"], leader_result], [exit_at, 0, trade, result, nil, leader_result]]
        end.sort_by { |at, kind, trade, _| [at, kind, trade.fetch("sub_position_id")] }

        cursor = 0
        minutes = ((to - from) / 60).round
        # Geometric steps on each side of the midpoint, down to individual minutes.
        offsets = [0, 1, 2]
        offsets << offsets.last * 3 while offsets.last * 3 < minutes / 2
        offsets.pop if minutes / 2 - offsets.last < offsets.last - offsets[-2]
        samples = uniform ? (0..24).map { |i| minutes * i / 24 } : offsets + [minutes / 2] + offsets.reverse.map { |offset| minutes - offset }
        samples.map do |offset|
          at = from + offset * 60
          while cursor < events.size && events[cursor][0] <= at
            _, kind, trade, result, reason, leader_result = events[cursor]
            id = trade.fetch("sub_position_id")
            instrument = trade.fetch("instrument")
            if kind == 1
              if result && cash >= stake
                cash -= stake
                positions[id] = true
                held[instrument] += stake
              else
                skipped += 1
                skipped_reasons[reason || "insufficient_cash"] += 1
              end
            elsif positions.delete(id)
              pnl = stake * [BigDecimal(result), -1].max
              cash += stake + pnl
              last_close = { "instrument" => instrument, "pnl" => pnl.round(8).to_s("F") }
              held[instrument] -= stake
              held.delete(instrument) if held[instrument].zero?
              closed += 1
            end
            if kind == 1
              if leader_result && leader_cash >= stake
                leader_cash -= stake
                leader_positions[id] = true
              else
                leader_skipped += 1
              end
            elsif leader_positions.delete(id)
              leader_cash += stake + stake * [leader_result, -1].max
              leader_closed += 1
            end
            cursor += 1
          end
          { "at" => at.utc.iso8601, "cash" => cash.round(8).to_s("F"),
            "allocated" => held.transform_values { |n| n.round(8).to_s("F") },
            "leader_balance" => (leader_cash + leader_positions.size * stake).round(8).to_s("F"),
            "leader_closed" => leader_closed, "leader_skipped" => leader_skipped,
            "last_close" => last_close, "closed" => closed, "skipped" => skipped, "skipped_reasons" => skipped_reasons.dup }
        end
      end
    end
  end
end
