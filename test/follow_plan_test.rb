# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/zero_x_da/trading_lab/follow_plan"

class FollowPlanTest < Minitest::Test
  Plan = ZeroXDA::TradingLab::FollowPlan

  def build(side: "long", leverage: "5", open_price: "1674.7", price: "1675.0", budget: "1000", exposure: [], instrument: "ETH-USDT-SWAP")
    Plan.build(position: { "side" => side, "leverage" => leverage, "open_price" => open_price }, instrument: instrument, price: price, budget: budget, exposure: exposure)
  end

  def test_a_long_stake_is_sized_from_the_budget_with_a_stop_and_a_worst_case_that_includes_costs
    plan = build
    # 2% of 1000 = 20 USDT may be lost at the stop; at 5x that costs 25% of margin + 5 * 2 * 15 bps = 26.5% of margin.
    assert_equal "go", plan["verdict"]
    assert_equal "75.47", plan["margin"]
    assert_equal "377.35", plan["notional"]
    assert_equal "1591.25", plan["stop"]
    assert_operator BigDecimal(plan["planned_loss"]), :<=, BigDecimal("20.01")
    assert_operator BigDecimal(plan["planned_loss"]), :>, BigDecimal("19.9")
  end

  def test_a_short_stop_is_above_the_price_and_leverage_is_capped
    plan = build(side: "short", leverage: "20")
    assert_equal "5.0", plan["leverage"]
    assert_operator BigDecimal(plan["stop"]), :>, BigDecimal("1675")
  end

  def test_the_other_stakes_on_the_same_contract_and_direction_reduce_then_block_a_new_one
    held = [{ instrument: "ETH-USDT-SWAP", side: "long", margin: "250" }]
    reduced = build(exposure: held)
    assert_equal %w[reduced same_direction 50.0], reduced.values_at("verdict", "reason", "margin")
    blocked = build(exposure: [{ instrument: "ETH-USDT-SWAP", side: "long", margin: "299.5" }])
    assert_equal %w[blocked same_direction], blocked.values_at("verdict", "reason")
    assert_nil blocked["margin"]
    other_side = build(exposure: [{ instrument: "ETH-USDT-SWAP", side: "short", margin: "250" }])
    assert_equal "go", other_side["verdict"]
  end

  def test_the_total_margin_is_limited_across_contracts
    held = %w[A B C].map { |name| { instrument: "#{name}-USDT-SWAP", side: "long", margin: "166.5" } }
    plan = build(exposure: held)
    assert_equal %w[blocked total_exposure], plan.values_at("verdict", "reason")
  end

  def test_a_price_that_ran_past_the_traders_entry_is_late_and_not_chased
    assert_equal %w[late price_ran_past_entry], build(price: "1700").values_at("verdict", "reason")
    assert_equal "go", build(price: "1650")["verdict"]
    assert_equal "go", build(side: "short", price: "1700")["verdict"]
  end

  def test_missing_budget_or_price_is_named_not_guessed
    assert_equal({ "verdict" => "no_budget" }, build(budget: nil))
    assert_equal({ "verdict" => "no_price" }, build(price: nil))
  end

  def test_a_budget_too_small_for_a_stake_is_blocked
    assert_equal %w[blocked too_small], build(budget: "10").values_at("verdict", "reason")
  end
end
