# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"

module ZeroXDA
  module TradingLab
    # When a lead trader's recent closes are consecutive losses. Pure: it reads closed positions
    # as OKX's public history reports them and decides nothing about who is told.
    #
    # A streak is every close, newest first, up to the last one that did not lose money. A close at
    # exactly zero is not a loss, so it ends a streak like a win does. The streak is identified by
    # the close that ended it (`after`), so a streak that grows from two losses to three is the
    # same streak and is announced once, while a new streak after a win is a new one.
    module LeadLossStreak
      # Losses in a row that make a trader worth reconsidering (the owner's rule of 2026-11-28).
      THRESHOLD = 2
      SAMPLE = 5

      # `closes` are rows of OKX public-subpositions-history as the client returns them
      # (`sub_position_id`, `closed_at_ms`, `closed_at`, `leader_pnl_ratio`). `exhausted` says the
      # rows are the trader's whole public history; when they are not and no close ends the streak
      # inside them, the streak's start is unknown and nothing is claimed.
      # Returns nil, or the streak: how long, what ended the one before it, and how it looks.
      def self.assess(closes, exhausted:, threshold: THRESHOLD)
        raise ArgumentError, "threshold must be at least 1" unless threshold.is_a?(Integer) && threshold >= 1
        newest_first = closes.sort_by { |close| [close.fetch("closed_at_ms"), close.fetch("sub_position_id").to_i] }.reverse
        streak = newest_first.take_while { |close| BigDecimal(close.fetch("leader_pnl_ratio")).negative? }
        return nil if streak.size < threshold
        ended_by = newest_first[streak.size]
        return nil if ended_by.nil? && !exhausted
        {
          "losses" => streak.size,
          "after" => ended_by&.fetch("sub_position_id"),
          "last_closed_at" => streak.first.fetch("closed_at"),
          "pnl_ratios" => streak.first(SAMPLE).map { |close| close.fetch("leader_pnl_ratio") }
        }
      end
    end
  end
end
