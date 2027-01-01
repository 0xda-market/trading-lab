# © 2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "time"
require_relative "lead_copy_result"
require_relative "okx_lead_traders"
require_relative "okx_mark_history"
require_relative "research_store"

module ZeroXDA
  module TradingLab
    # The watcher stops reading a trader nobody follows any more, and his open positions stay without an
    # end in LeadCopyResult. This asks OKX about each of them by its id and returns the rows completed:
    # still open at today's mark price, or closed, leaving at OKX's mark price LAG after the trader did.
    # Such an exit is an estimate (`late_end`): the lab kept no quote, and the spread is not in it. What
    # OKX does not say stays unknown. Writes nothing.
    class LeadCopyLateEnds
      # Seconds from a trader's close to the follower's: what the lab usually needs to see an event.
      LAG = 330
      # Bounds the report's time; the newest openings come first.
      MAX_LOOKUPS = 250
      # OKX is refusing this address; the watcher reads from the same one, so the report stops asking.
      MAX_FAILURES_IN_A_ROW = 5

      def initialize(okx:, history:)
        @okx = okx
        @history = history
      end

      # The rows in their order, and how many lookups ended in what.
      def call(rows, now:)
        lost = rows.select { |row| row["status"] == "open" && LeadCopyResult.copy(row, now)["end"] == "unknown" }
        found = {}.compare_by_identity
        lost.last(MAX_LOOKUPS).reverse_each do |row|
          found[row] = find(row, now)
          break if found.size >= MAX_FAILURES_IN_A_ROW && found.values.last(MAX_FAILURES_IN_A_ROW).all? { |answer, _| answer == "failed" }
        end
        counts = found.values.map(&:first).tally.sort.to_h
        counts["not_asked"] = lost.size - found.size if lost.size > found.size
        [rows.map { |row| found.key?(row) ? row.merge(found[row].last) : row }, counts]
      end

      private

      def find(row, now)
        ending = @okx.ending(row["unique_code"], row["sub_position_id"])
        return ["not_found", {}] unless ending
        return still_open(ending, now) if ending["status"] == "open"

        left = Time.at(Rational(ending["closed_at_ms"], 1000)).utc + LAG
        return ["closed_just_now", {}] if left > now
        price = @history.price(row["instrument"], (left.to_r * 1000).to_i).to_s("F")
        ["closed", { "status" => "closed", "late_end" => true, "close_price" => ending["close_price"], "exchange_closed_at" => ending["closed_at"],
                     "exit_observed_at" => left.iso8601(3), "exit_quote" => { "status" => "fresh", "bid" => price, "ask" => price, "last" => price } }]
      rescue OkxMarkHistory::Missing
        ["closed_without_price", {}]
      rescue OkxPublic::Error, ResearchStore::Unavailable # the store keeps the turn for OKX
        ["failed", {}]
      end

      def still_open(ending, now)
        return ["open_without_price", {}] unless ending["mark_price"]
        ["open", { "mark_price" => ending["mark_price"], "last_seen_at" => now.iso8601(6) }]
      end
    end
  end
end
