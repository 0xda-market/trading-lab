# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"

module ZeroXDA
  module TradingLab
    # The step a person takes after saying "yes" to a trader's opening: how much margin to put in, where
    # the idea is wrong, and what that costs at worst, all from the person's own budget. Pure: it reads
    # numbers and decides nothing about orders; the person places any order on the exchange themselves.
    #
    # The limits are explicit and share-of-budget, so they scale with the budget and are the same for
    # every trader and instrument:
    #   * the follower's leverage is the trader's, capped at MAX_LEVERAGE;
    #   * the idea is wrong when the price has cost LOSS_AT_STOP of the margin;
    #   * one stake risks at most MAX_LOSS_SHARE of the budget at that point, costs included
    #     (a taker fee and an allowance for worse execution, on entry and on exit);
    #   * all open stakes together hold at most TOTAL_SHARE of the budget as margin, and stakes on
    #     the same contract in the same direction at most SAME_SIDE_SHARE of it, because several
    #     traders long the same coin are one bet, not several;
    #   * a price that has already run LATE_DRIFT past the trader's entry is a worse bet than the
    #     trader's, so the plan says "late" instead of chasing;
    #   * a trader above MAX_TRADER_LEVERAGE is not followed at all: a move of a few percent liquidates
    #     the trader, the lab's signal comes minutes late, and the follower's stop is not his;
    #   * a trader the lab has measured on fewer than MIN_MEASURED_TRADES trades is not followed: a
    #     hit rate on so few is luck as often as skill.
    class FollowPlan
      MAX_LEVERAGE = 5
      MAX_TRADER_LEVERAGE = 20
      MIN_MEASURED_TRADES = 20
      LOSS_AT_STOP = BigDecimal("0.25")
      MAX_LOSS_SHARE = BigDecimal("0.02")
      STAKE_SHARE = BigDecimal("0.10")
      TOTAL_SHARE = BigDecimal("0.50")
      SAME_SIDE_SHARE = BigDecimal("0.30")
      LATE_DRIFT = BigDecimal("0.01")
      FEE_BPS = 5
      SLIPPAGE_BPS = 10
      MIN_MARGIN = BigDecimal("1")
      VERDICTS = %w[go reduced late blocked no_budget no_price].freeze

      # `position` has side, leverage, open_price; `price` is what a follower could enter at now;
      # `exposure` lists the person's other open stakes as { instrument:, side:, margin: }; `record` is
      # the trader's LeadTraderScore.summary, and a trader without one is a trader without a record.
      def self.build(position:, instrument:, price:, budget:, exposure: [], record: nil)
        refusal = refuse(position, record)
        return refusal if refusal
        return { "verdict" => "no_budget" } if budget.nil?
        return { "verdict" => "no_price" } if price.nil?

        budget = BigDecimal(budget.to_s)
        price = BigDecimal(price.to_s)
        side = position.fetch("side")
        entry = BigDecimal(position.fetch("open_price").to_s)
        leverage = [BigDecimal(position.fetch("leverage").to_s), BigDecimal(MAX_LEVERAGE)].min
        sign = side == "long" ? 1 : -1
        cost = leverage * 2 * (BigDecimal(FEE_BPS + SLIPPAGE_BPS) / 10_000)
        loss_per_margin = LOSS_AT_STOP + cost
        drift = sign * (price - entry) / entry

        held = exposure.sum(BigDecimal(0)) { |stake| BigDecimal(stake.fetch(:margin).to_s) }
        same = exposure.select { |stake| stake.fetch(:instrument) == instrument && stake.fetch(:side) == side }
                       .sum(BigDecimal(0)) { |stake| BigDecimal(stake.fetch(:margin).to_s) }
        wanted = [STAKE_SHARE * budget, MAX_LOSS_SHARE * budget / loss_per_margin].min
        total_room = TOTAL_SHARE * budget - held
        side_room = SAME_SIDE_SHARE * budget - same
        capped = [total_room, side_room].min < wanted
        limit = total_room <= side_room ? "total_exposure" : "same_direction"
        margin = [wanted, total_room, side_room].min.round(2, BigDecimal::ROUND_DOWN)
        stop = price * (1 - sign * LOSS_AT_STOP / leverage)
        verdict, reason =
          if margin < MIN_MARGIN then ["blocked", capped ? limit : "too_small"]
          elsif drift > LATE_DRIFT then ["late", "price_ran_past_entry"]
          elsif capped then ["reduced", limit]
          else ["go", nil]
          end
        plan = { "verdict" => verdict, "reason" => reason, "side" => side, "leverage" => plain(leverage), "entry_trader" => plain(entry),
                 "price" => plain(price), "drift" => plain(drift.round(4)), "budget" => plain(budget) }
        return plan if verdict == "blocked"
        plan.merge("margin" => plain(margin), "notional" => plain((margin * leverage).round(2)), "quantity" => plain((margin * leverage / price).round(6)),
                   "stop" => plain(stop.round(price_places(price))), "planned_loss" => plain((margin * loss_per_margin).round(2, BigDecimal::ROUND_UP)),
                   "loss_at_stop_share" => plain(LOSS_AT_STOP), "fee_bps_per_side" => FEE_BPS, "slippage_bps_per_side" => SLIPPAGE_BPS)
      end

      # A trader nobody should copy is refused before anything about the person's budget is asked.
      def self.refuse(position, record)
        leverage = BigDecimal(position.fetch("leverage").to_s)
        measured = record && record["trades_measured"]
        reason = if leverage > MAX_TRADER_LEVERAGE then "leverage_too_high"
                 elsif measured.nil? || measured < MIN_MEASURED_TRADES then "thin_record"
                 end
        return unless reason

        { "verdict" => "blocked", "reason" => reason, "side" => position.fetch("side"), "leverage" => plain(leverage),
          "trades_measured" => measured || 0, "min_trades" => MIN_MEASURED_TRADES, "max_leverage" => MAX_TRADER_LEVERAGE }
      end

      def self.plain(value) = value.to_s("F")

      # Keep four significant digits past the integer part for cheap coins, two for expensive ones.
      def self.price_places(price) = price >= 100 ? 2 : price >= 1 ? 4 : 8
      private_class_method :refuse, :plain, :price_places
    end
  end
end
