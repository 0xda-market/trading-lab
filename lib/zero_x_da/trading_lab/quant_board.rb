# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "time"
require_relative "quant_replay"
require_relative "quant_report"

module ZeroXDA
  module TradingLab
    # The BTC paper experiment as one document for a screen. Pure: it reads scored windows
    # (QuantScores#windows) and never orders anything.
    #
    # Everything counts from the first recorded window. A verdict is given once a week, at the
    # end of the week: a result that is watched all the time leaves the reach of luck by chance.
    module QuantBoard
      STEP = 300
      WEEK = 2016
      # Chosen before the first window was recorded. The best of four would be luck again.
      MAIN = "kalman_twap"
      TRADES = 50
      # A window is settled and scored this long after its opening at the latest.
      DUE = 660

      module_function

      def call(windows, now:, complete:)
        windows = windows.sort_by(&:first)
        reasons = windows.filter_map(&:last).tally
        first = windows.find { |_, result, _| result }&.first
        head = { "complete" => complete, "main" => MAIN, "start_balance" => QuantReplay::INITIAL.to_s("F"),
                 "shares" => QuantReplay::SIZE, "min_edge" => QuantReplay::EDGE.to_s("F"), "min_trades" => QuantReport::MIN_TRADES }
        return head.merge("windows" => { "recorded" => 0, "rejected" => reasons.values.sum }, "rejected_reasons" => reasons) unless first

        counted = windows.select { |start, _, _| start >= first }
        recorded = counted.select { |_, result, _| result }
        due = [(now.to_i - DUE) / STEP * STEP, counted.last.first].max
        accounts = QuantReplay::MODELS.to_h { |name| [name, account(name, recorded)] }
        main = accounts.fetch(MAIN)
        week = (due - first) / STEP / WEEK
        head.merge(
          "windows" => { "first" => iso(first), "last" => iso(recorded.last.first), "due" => (due - first) / STEP + 1,
                         "recorded" => recorded.size, "lost_in_a_row" => (due - recorded.last.first) / STEP,
                         "mismatches" => recorded.count { |_, result, _| result["mismatch"] } },
          "week" => { "number" => week + 1, "ends_at" => iso(first + (week + 1) * WEEK * STEP) },
          "gaps" => gaps(counted, first + week * WEEK * STEP, due),
          "models" => accounts.transform_values { |trades| summary(trades) },
          "weeks" => (1..(due - first + STEP) / STEP / WEEK).map { |number| verdict(main, number, first + number * WEEK * STEP) },
          "curve" => curve(main),
          "trades" => main.last(TRADES).reverse.map { |trade| trade.merge("start" => iso(trade["start"])) }
        )
      end

      # The filled trades of one model on one running balance.
      def account(name, recorded)
        cash = QuantReplay::INITIAL
        recorded.filter_map do |start, result, _|
          trade = result.fetch("models").fetch(name)
          next unless trade["status"] == "paper_fill"
          price, fee, pnl = trade.values_at("price", "fee", "pnl").map { |value| BigDecimal(value) }
          # The replay's own rule: a trade that the balance cannot pay for is not made.
          next if price * QuantReplay::SIZE + fee > cash
          cash += pnl
          trade.slice("side", "price", "fee", "pnl", "p_up").merge("start" => start, "outcome" => result["outcome"], "net" => money(cash - QuantReplay::INITIAL))
        end
      end

      def summary(trades)
        prices = trades.map { |trade| trade["price"].to_f }
        # A winning share pays 1. This many wins would have paid for every share and fee.
        cost = trades.sum(0) { |trade| BigDecimal(trade["price"]) + BigDecimal(trade["fee"]) / QuantReplay::SIZE }
        { "trades" => trades.size, "wins" => trades.count { |trade| trade["side"] == trade["outcome"] },
          "break_even_wins" => cost.ceil, "net_pnl" => trades.empty? ? "0.0" : trades.last["net"],
          "luck" => QuantReport.luck(prices).round(2) }
      end

      def verdict(trades, number, finish)
        until_then = trades.select { |trade| trade["start"] < finish }
        pairs = until_then.map { |trade| [trade["price"].to_f, trade["pnl"].to_f] }
        summary(until_then).merge("number" => number, "ended_at" => iso(finish), "verdict" => QuantReport.result({}, pairs)["verdict"])
      end

      # The last trade of each hour: [time, net, luck, trades].
      def curve(trades)
        prices = trades.map { |trade| trade["price"].to_f }
        last = trades.each_index.group_by { |index| trades[index]["start"] / 3600 }.map { |_, indexes| indexes.last }
        last.map { |index| [iso(trades[index]["start"]), trades[index]["net"], QuantReport.luck(prices[0..index]).round(2), index + 1] }
      end

      # Runs of windows without a record since `from`. A window without a reason was never finished.
      def gaps(windows, from, due)
        found = windows.to_h { |start, result, reason| [start, [result, reason]] }
        lost = (from..due).step(STEP).reject { |start| found.dig(start, 0) }
        lost.slice_when { |a, b| b != a + STEP || found.dig(a, 1) != found.dig(b, 1) }
            .map { |run| { "from" => iso(run.first), "windows" => run.size, "reason" => found.dig(run.first, 1) } }
      end

      def money(value)
        value.to_s("F")
      end

      def iso(seconds)
        Time.at(seconds).utc.iso8601
      end
    end
  end
end
