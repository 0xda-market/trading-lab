# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require_relative "lead_copy_result"
require_relative "isolated_margin"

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
      LEVELS = { "1x" => 1, "3x" => 3, "trader" => nil }.freeze

      # The same at every leverage, so said once.
      SHARED = %w[trades traders effective_traders period_days periods].freeze

      def initialize(history)
        @margin = IsolatedMargin.new(history)
      end

      def call(rows, now:)
        taken = rows.map { |row| LeadCopyResult.copy(row, now) }.reject { |item| item["refused"] }
        known, rest = taken.partition { |item| LeadTraderScore.positive?(item["opening_leverage"]) }
        allowed, above = known.partition { |item| leverage(item) <= MAX_LEVERAGE }
        ended, unknown = allowed.partition { |item| item["end"] != "unknown" }
        paths = ended.select { |item| IsolatedMargin.supported?(item) }.map { |item| item.merge(IsolatedMargin.path(item, item["held"])) }
        @margin.load(paths)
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

      # Every leverage of one copy, or nil when OKX no longer serves what it went through.
      def measure(item)
        payments = @margin.funding(item)
        move = BigDecimal(item["follower_return"]) + payments.values.sum
        item.merge("outcomes" => LEVELS.to_h do |name, fixed|
          times = fixed || leverage(item)
          floor = -1 - times * FEE
          free = times * move
          gone, certain = @margin.liquidated_at(item, times, payments)
          raise OkxMarkHistory::Missing if gone && !certain
          [name, { "return" => gone ? floor : [free, floor].max, "free" => free, "liquidated" => !gone.nil? }]
        end)
      rescue OkxMarkHistory::Missing
        nil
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
