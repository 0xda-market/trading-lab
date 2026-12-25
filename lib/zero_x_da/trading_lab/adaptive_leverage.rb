# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"

module ZeroXDA
  module TradingLab
    # Opt-in historical research on one leader's quoted positions. Each bank has
    # identical entry/exit scheduling and margin rules; only leverage differs.
    # This is a candle-based stress model, not an exchange liquidation engine.
    class AdaptiveLeverage
      LEVERAGES = [1, 3, 5, 10].freeze
      WIDTH = 60_000
      MARGIN_SHARE = BigDecimal("0.1")
      STOP = BigDecimal("0.02")
      MAINTENANCE = BigDecimal("0.005")
      ZERO = BigDecimal("0")

      def initialize(initial:, margin_cap:, fee:, slippage:, exposure_cap:)
        @initial, @margin_cap, @fee, @slippage, @exposure_cap = initial, margin_cap, fee, slippage, exposure_cap
      end

      def call(positions, plans, mark_bar, history: nil)
        @with_history = !history.nil?
        excluded = Hash.new(0)
        samples = positions.each_with_index.filter_map do |position, i|
          plan = plans[i]
          reason = if !plan
                     "missing_quote"
                   elsif !position["instrument"].to_s.end_with?("-USDT-SWAP")
                     "unsupported_instrument"
                   elsif !complete?(plan, mark_bar)
                     "incomplete_minute_path"
                   end
          if reason
            excluded[reason] += 1
            next
          end
          data = history&.call(position.fetch("instrument"), plan[:open_at], plan[:close_at])
          if data.is_a?(Symbol)
            excluded[data.to_s] += 1
            next
          end
          sample(position, plan, i, data)
        end.sort_by { |s| [s[:entry_at], s[:index]] }

        # Identical opportunity set for every bank, even if a stop frees margin
        # earlier. Overlapping historical positions remain research observations.
        selected = []
        samples.each do |s|
          if selected.any? && s[:entry_at] < selected.last[:exit_at]
            excluded["overlapping_position"] += 1
          else
            selected << s
          end
        end
        decisions = selected.map do |s|
          prior = samples.select { |past| past[:group] == s[:group] && past[:exit_at] < s[:entry_at] }
          [s, decision(prior)]
        end
        banks = LEVERAGES.to_h { |lever| ["fixed_#{lever}x", bank(decisions, lever)] }
        banks["adaptive"] = bank(decisions, nil)
        {
          "version" => history ? "adaptive_leverage_v2" : "adaptive_leverage_v1", "paper_only" => true,
          "coverage" => { "positions" => positions.size, "complete_paths" => samples.size,
                          "opportunities" => selected.size, "excluded" => excluded },
          "model" => { "margin_share" => num(MARGIN_SHARE), "margin_cap" => num(@margin_cap),
                       "stop_underlying" => num(STOP), "maintenance_proxy" => num(MAINTENANCE),
                       "fee_rate" => num(@fee), "slippage_rate" => num(@slippage),
                       "funding_included" => !history.nil?, "mark_price_included" => !history.nil?,
                       "drawdown_basis" => "realized_only",
                       "training" => "same instrument and side; strictly earlier follower exits" },
          "banks" => banks
        }
      end

      private

      def complete?(p, bar)
        return false unless bar == "1m" && p[:close_at] > p[:open_at]
        return false unless p[:open_at] % WIDTH == 0 && p[:close_at] % WIDTH == 0
        path = p[:path]
        count = (p[:close_at] - p[:open_at]) / WIDTH
        path.size == count && path.each_with_index.all? do |(at, high, low, close), i|
          at == p[:open_at] + i * WIDTH && close && low.positive? && high >= low && close.between?(low, high)
        end
      end

      def sample(position, p, index, data)
        sign = p[:long] ? 1 : -1
        entry = p[:open_price] * (1 + sign * @slippage)
        exit_price = p[:close_price] * (1 - sign * @slippage)
        payments = {}
        data&.fetch(:rates)&.each do |at, rate|
          payments[at] = -sign * rate * data[:marks].fetch(at)[:open] / entry
        end
        movement = sign * (exit_price / entry - 1)
        mae, mfe = excursions(sign, entry, p[:path], exit_price)
        {
          index: index, id: position.fetch("sub_position_id").to_s,
          group: [position["instrument"], position["side"]], entry_at: p[:open_at], exit_at: p[:close_at],
          sign: sign, entry: entry, exit: exit_price,
          mae: mae, mfe: mfe,
          marks: data && data[:marks], payments: payments,
          net_return: movement + payments.values.sum - @fee * (1 + exit_price / entry),
          path: p[:path]
        }
      end

      # Adverse and favorable excursions relative to entry over the candles held, including the exit itself.
      def excursions(sign, entry, candles, exit_price)
        moves = candles.flat_map { |_, high, low, _| [sign * (high / entry - 1), sign * (low / entry - 1)] }
        moves << sign * (exit_price / entry - 1)
        [[ZERO, -moves.min].max, [ZERO, moves.max].max]
      end

      # Thresholds are hypotheses, not fitted probabilities. Low win rate can
      # qualify if the net payoff is positive and prior adverse excursions are small.
      def decision(history)
        n = history.size
        mean = n.zero? ? nil : history.sum { |s| s[:net_return] } / n
        sorted = history.map { |s| s[:mae] }.sort
        p90 = n.zero? ? nil : sorted[(n * 9 + 9) / 10 - 1]
        lever = if n < 20
                  1
                elsif mean <= 0
                  0
                elsif n >= 80 && p90 <= BigDecimal("0.005")
                  10
                elsif n >= 40 && p90 <= BigDecimal("0.01")
                  5
                elsif p90 <= STOP
                  3
                else
                  1
                end
        { "leverage" => lever, "sample_size" => n, "mean_net_return" => mean && num(mean),
          "mae_p90" => p90 && num(p90), "reason" => n < 20 ? "warmup" : (lever.zero? ? "nonpositive_expectancy" : "historical_mae") }
      end

      def bank(decisions, fixed)
        equity = peak = @initial
        drawdown = ZERO
        trades = []
        funding_total = ZERO
        skipped = Hash.new(0)
        decisions.each do |s, evidence|
          lever = fixed || evidence.fetch("leverage")
          if lever.zero?
            skipped["nonpositive_expectancy"] += 1
            next
          end
          # Reserve entry fees and obey the existing exposure cap on margin.
          margin = [equity * MARGIN_SHARE, equity * @exposure_cap, @margin_cap,
                    equity / (1 + lever * @fee)].min
          if margin <= 0
            skipped["no_cash"] += 1
            next
          end
          result = settle(s, margin, lever)
          funding_total += result[:funding]
          equity += result.fetch(:pnl)
          peak = [peak, equity].max
          drawdown = [drawdown, (peak - equity) / peak].max
          trades << { "sub_position_id" => s[:id], "instrument" => s[:group][0], "side" => s[:group][1],
                      "entry_at_ms" => s[:entry_at], "leader_exit_at_ms" => s[:exit_at],
                      "leverage" => lever, "margin" => num(margin), "notional" => num(margin * lever),
                      # Excursions of this account's position through its modeled exit; signal_* cover the
                      # whole follower path, the observation the adaptive rule learns from.
                      "mae" => num(result[:mae]), "mfe" => num(result[:mfe]),
                      "signal_mae" => num(s[:mae]), "signal_mfe" => num(s[:mfe]),
                      "pnl" => num(result[:pnl]), "fees" => num(result[:fees]),
                      "exit_reason" => result[:reason], "decision" => evidence }
          trades.last["funding_pnl"] = num(result[:funding]) if s[:marks]
        end
        wins = trades.count { |t| BigDecimal(t["pnl"]).positive? }
        gains = trades.sum { |t| [BigDecimal(t["pnl"]), ZERO].max }
        losses = trades.sum { |t| [-BigDecimal(t["pnl"]), ZERO].max }
        summary = { "equity" => num(equity), "net_pnl" => num(equity - @initial), "closed" => trades.size,
          "wins" => wins, "win_rate" => trades.empty? ? nil : num(BigDecimal(wins) / trades.size),
          "profit_factor" => losses.zero? ? nil : num(gains / losses),
          "max_drawdown_realized" => num(drawdown),
          "liquidation_proxies" => trades.count { |t| t["exit_reason"] == "liquidation_proxy" },
          "skipped" => skipped, "trades" => trades }
        summary["funding_pnl"] = num(funding_total) if @with_history
        summary
      end

      def settle(s, margin, lever)
        notional = margin * lever
        entry_fee = notional * @fee
        price = s[:exit]
        reason = "leader_exit"
        # No intrabar ordering is known: stress the stop at the adverse candle
        # extreme (including slippage), and detect a maintenance breach first.
        prices = s[:path].lazy.map { |_, high, low, _| (s[:sign].positive? ? low : high) * (1 - s[:sign] * @slippage) }
        funding = ZERO
        held = s[:path].size
        prices.chain([price]).each_with_index do |adverse, i|
          ratio = adverse / s[:entry]
          risk_ratio = ratio
          if s[:marks]
            if i < s[:path].size
              at = s[:path][i][0]
              funding += notional * s[:payments].fetch(at, ZERO)
              mark = s[:marks].fetch(at)
              risk_ratio = mark.fetch(s[:sign].positive? ? :low : :high) / s[:entry]
            else
              # The closing fill has no held candle or settlement.
              risk_ratio = nil
            end
          end
          if risk_ratio && margin + funding + notional * s[:sign] * (risk_ratio - 1) <= notional * risk_ratio * (MAINTENANCE + @fee)
            mae, mfe = excursions(s[:sign], s[:entry], s[:path].first(i + 1), adverse)
            return { funding: funding, pnl: -margin - entry_fee, fees: entry_fee, reason: "liquidation_proxy", mae: mae, mfe: mfe }
          end
          if s[:sign] * (ratio - 1) <= -STOP
            price = adverse
            reason = "stop_stress"
            held = i + 1
            break
          end
        end
        ratio = price / s[:entry]
        close_fee = notional * ratio * @fee
        gross = notional * s[:sign] * (ratio - 1)
        mae, mfe = excursions(s[:sign], s[:entry], s[:path].first(held), price)
        { funding: funding, pnl: [gross + funding - close_fee, -margin].max - entry_fee,
          fees: entry_fee + close_fee, reason: reason, mae: mae, mfe: mfe }
      end

      def num(value)
        BigDecimal(value.to_s).round(8).to_s("F")
      end
    end
  end
end
