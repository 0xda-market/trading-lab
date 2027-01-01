# frozen_string_literal: true
# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "json"
require "time"
require_relative "quant_check"
require_relative "quant_replay"

module ZeroXDA
  module TradingLab
    # The paper result of everything capture-quant has recorded in one directory.
    module QuantReport
      # Fewer trades than this are not enough for a normal approximation.
      MIN_TRADES = 30

      module_function

      def call(root)
        rows = []
        reasons = Hash.new(0)
        lost = []
        unfinished = 0
        Dir.children(root).grep(/\A\d+\z/).sort_by(&:to_i).each do |name|
          row, rejected = %w[row.jsonl rejected].map { |file| File.join(root, name, file) }
          if File.file?(row)
            rows << JSON.parse(File.read(row))
            next
          elsif File.file?(rejected)
            reasons[reason(File.read(rejected))] += 1
          else
            unfinished += 1
          end
          lost << name.to_i
        end
        # With nothing to replay, the counts and reasons are all there is to explain why.
        if rows.empty?
          return { "windows" => { "recorded" => 0, "rejected" => reasons.values.sum, "unfinished" => unfinished,
                                  "rejected_reasons" => reasons } }
        end
        report(rows, reasons, unfinished, lost)
      end

      def reason(text)
        text.strip.delete_prefix("collect-quant: ").gsub(/\d+/, "N")
      end

      def report(rows, reasons, unfinished, lost)
        limited = QuantReplay::MODELS.to_h { |name| [name, QuantCheck::LimitedAccount.new] }
        replay = QuantReplay.call(rows, limited: limited)
        first, last = rows.values_at(0, -1).map { |row| row["start"] }
        { "windows" => { "first" => Time.at(first).utc.iso8601, "last" => Time.at(last).utc.iso8601,
                         "recorded" => rows.size, "rejected" => reasons.values.sum, "unfinished" => unfinished,
                         # Windows between the first and last recorded one that left no directory.
                         "absent" => replay.dig("missing_windows", "all") - lost.count { |start| start.between?(first, last) },
                         "rejected_reasons" => reasons },
          "source" => replay["source"], "proxy_mismatches" => replay["proxy_mismatches"],
          "start_balance" => QuantReplay::INITIAL.to_s("F"), "trade_limit" => QuantReplay::LIMIT.to_s("F"),
          "limits" => { "day" => QuantCheck::DAY_LOSS.to_s("F"), "peak" => QuantCheck::PEAK_LOSS.to_s("F") },
          "bets_columns" => QuantCheck::BETS,
          "models" => replay.dig("summary", "all").to_h do |name, summary|
            filled = replay["windows"].map { |window| window.dig("models", name) }.select { |trade| trade["pnl"] }
            trades = filled.map { |trade| trade.values_at("price", "pnl").map(&:to_f) }
            [name, result(summary, trades).merge(QuantCheck.call(replay["windows"], name), "limited" => limited.fetch(name).summary)]
          end }
      end

      # At a fair price a share wins as often as it costs. Two standard deviations of such trades
      # are the reach of luck. The observed results would understate it: a run of cheap wins
      # at 95 cents shows almost no spread until the first loss.
      def luck(prices)
        2 * QuantReplay::SIZE * Math.sqrt(prices.sum { |price| price * (1 - price) })
      end

      def result(summary, trades)
        net = trades.sum(&:last)
        range = if trades.size >= MIN_TRADES
                  spread = luck(trades.map(&:first))
                  [(net - spread).round(2), (net + spread).round(2)]
                end
        verdict = if range.nil? then "too few trades"
                  elsif range.first.positive? then "above zero"
                  elsif range.last.negative? then "below zero"
                  else "within luck"
                  end
        summary.slice("fills", "wins", "net_pnl", "fees", "max_drawdown", "statuses")
               .merge("luck_range" => range, "verdict" => verdict)
      end
    end
  end
end
