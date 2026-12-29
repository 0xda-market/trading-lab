# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "time"

module ZeroXDA
  module TradingLab
    # The arithmetic of a paper hint for OKX's "BTC Up or Down 5min" event contract.
    # Pure: no clock, network or orders.
    #
    # The contract pays 1 USDT when the average of the last 30 one-second index prices is at or
    # above the opening price (Up) or below it (Down).
    module QuantHint
      WINDOW = 300
      # Hint this long before the end, so that a person has time to act.
      LEAD = 120
      # The paper purchase is made at the price found this long after the hint.
      REACTION = 20
      AVERAGED = 30
      # One-minute moves of the last hour give the volatility.
      MOVES = 60
      # Fixed before the first hint. More than twice the edge of the automatic experiment,
      # because a person buys later and at a worse price.
      EDGE = BigDecimal("0.05")
      STAKE = BigDecimal("1")
      # No more bets on a UTC day that has lost this much.
      DAILY_LOSS = BigDecimal("5")
      # The forecast is judged on whole weeks of windows. A comparison that is watched all the
      # time looks decided by chance sooner or later.
      WEEK = 2016
      # OKX taker fee: rate × contracts × price × (1 − price).
      FEE = BigDecimal("0.045")
      TICK = BigDecimal("0.01")
      # The variance of the settlement average seen from the hint, in one-second steps.
      STEPS = LEAD - AVERAGED + 1 + (1...AVERAGED).sum { |i| (i / AVERAGED.to_f)**2 }

      module_function

      # Probability of Up. `closes` are consecutive one-minute closes, oldest first.
      def chance(price, strike, closes)
        raise ArgumentError, "expected #{MOVES + 1} minute closes" unless closes.size == MOVES + 1
        raise ArgumentError, "prices must be positive" unless [price, strike, *closes].all?(&:positive?)
        moves = closes.each_cons(2).map { |a, b| Math.log(b / a) }
        variance = moves.sum { |move| move**2 } / moves.size / 60
        raise ArgumentError, "price has zero variance" unless variance.positive?
        0.5 * Math.erfc(-Math.log(price / strike) / Math.sqrt(2 * variance * STEPS))
      end

      # The better purchase that still has the edge, or nil. `asks` is { side => [[price, size], ...] }.
      def choose(p_up, asks)
        asks.filter_map do |side, levels|
          chance = BigDecimal((side == "up" ? p_up : 1 - p_up).to_s)
          limit = limit(chance)
          next unless limit
          contracts = (STAKE / (limit + fee(limit))).floor(1)
          bought = buy(levels, limit, contracts)
          next unless bought
          edge = chance - (bought[:cost] + bought[:fee]) / contracts
          { "side" => side, "limit" => text(limit), "contracts" => text(contracts), "price" => average(bought, contracts), "edge" => edge }
        end.max_by { |choice| choice["edge"] }&.then { |choice| choice.merge("edge" => text(choice["edge"].round(4))) }
      end

      # The highest price that leaves the edge after the fee.
      def limit(chance)
        99.downto(1).map { |cents| cents * TICK }.find { |price| chance - price - fee(price) >= EDGE }
      end

      # Takes `contracts` from the best prices up to `limit`; nil when there are not enough.
      def buy(levels, limit, contracts)
        left = contracts
        cost = fees = BigDecimal("0")
        levels.sort_by(&:first).each do |price, size|
          break if price > limit || left.zero?
          taken = [left, size].min
          cost += taken * price
          fees += taken * fee(price)
          left -= taken
        end
        { cost: cost, fee: fees } if left.zero?
      end

      # What the hint would have paid, or nil when the later book had no such price.
      def fill(hint, asks)
        contracts = BigDecimal(hint.fetch("contracts"))
        bought = buy(asks.fetch(hint.fetch("side")), BigDecimal(hint.fetch("limit")), contracts)
        bought && { "price" => average(bought, contracts), "cost" => text(bought[:cost]), "fee" => text(bought[:fee].round(5)) }
      end

      def pnl(hint, fill, outcome)
        (hint.fetch("side") == outcome ? BigDecimal(hint.fetch("contracts")) : 0) - BigDecimal(fill.fetch("cost")) - BigDecimal(fill.fetch("fee"))
      end

      # `bets` are settled hints with something to buy, oldest first: { start, hint, later, result }.
      def account(bets)
        filled = bets.select { |bet| bet["later"]&.key?("price") }
        spread = filled.sum do |bet|
          price = bet["later"]["price"].to_f
          bet["hint"]["contracts"].to_f**2 * price * (1 - price)
        end
        { "bets" => filled.size, "wins" => filled.count { |bet| bet["hint"]["side"] == bet["result"]["outcome"] },
          "net_pnl" => text(net(filled)), "fees" => text(filled.sum(BigDecimal("0")) { |bet| BigDecimal(bet["later"]["fee"]) }),
          # Two standard deviations of the same bets at fair prices.
          "luck" => (2 * Math.sqrt(spread)).round(2),
          # The price was gone after the reaction time, or nobody looked.
          "unfilled" => bets.count { |bet| bet["later"] && !bet["later"].key?("price") }, "unobserved" => bets.count { |bet| bet["later"].nil? } }
      end

      # Does the model know more than the market? `windows` are [chance of the model, chance the
      # market implied, 1 or 0], oldest first. The score is the mean squared error, so lower is better.
      # Every window counts, also those without a bet, which answers sooner than money can.
      def forecast(windows)
        whole = windows.first(windows.size / WEEK * WEEK)
        gap, error = difference(whole) unless whole.empty?
        verdict = if gap.nil? then nil
                  elsif gap + error < 0 then "model"
                  elsif gap - error > 0 then "market"
                  else "no difference"
                  end
        { "windows" => windows.size, "judged_every" => WEEK, "better" => verdict }.merge(windows.empty? ? {} : scores(windows))
      end

      def scores(windows)
        model, market = [0, 1].map { |i| windows.sum { |window| (window[i] - window[2])**2 } / windows.size }
        gap, error = difference(windows)
        { "model" => model.round(4), "market" => market.round(4), "difference" => gap.round(4), "error" => error.round(4) }
      end

      # The mean gap between the two scores and two standard errors of it.
      def difference(windows)
        gaps = windows.map { |model, market, up| (model - up)**2 - (market - up)**2 }
        mean = gaps.sum / gaps.size
        [mean, 2 * Math.sqrt(gaps.sum { |gap| (gap - mean)**2 }) / gaps.size]
      end

      def net(bets)
        bets.sum(BigDecimal("0")) { |bet| BigDecimal(bet["result"]["pnl"] || "0") }
      end

      def rules
        { "paper" => true, "stake" => text(STAKE), "min_edge" => text(EDGE), "daily_loss_limit" => text(DAILY_LOSS),
          "seconds_before_end" => LEAD, "reaction_seconds" => REACTION, "fee_rate" => text(FEE) }
      end

      def average(bought, contracts)
        text((bought[:cost] / contracts).round(4))
      end

      def fee(price)
        FEE * price * (1 - price)
      end

      def text(number)
        number.to_s("F")
      end
    end
  end
end
