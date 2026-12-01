# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"

module ZeroXDA
  module TradingLab
    # The rule by which a screening holds out the latest part of every replayed window, and what
    # the later parts say about the choice the earlier parts made. It reads only the results a
    # screening keeps, so whoever serves a kept screening needs neither the screener nor the replay.
    module LeadHoldout
      # The latest tenths of the replayed positions, by count, that the selection never sees.
      TENTHS = 3
      # Fewer copies than this in the later part confirm nothing, so the trader is not passed.
      MIN_COPIED = 10
      RULE = { "share" => "0.#{TENTHS}", "min_copied" => MIN_COPIED }.freeze
      # The reasons only the later part gives: a trader with one of them was selected by the earlier part.
      REASONS = %w[holdout_too_few holdout_loses].freeze

      # Over one screening's results: of the traders the earlier part selected and of those it
      # turned down, how many had enough later copies to measure, on how many of them the follower
      # earned there, and the average of his later returns. Pure; nil for a screening made before
      # parts were kept.
      def self.summary(results)
        judged = results.select { |item| item.dig("metrics", "holdout") }
        return nil if judged.empty?
        selected, turned_down = judged.partition { |item| item["passed"] || REASONS.include?(item["reason"]) }
        side = lambda do |items|
          returns = items.filter_map do |item|
            later = item.dig("metrics", "holdout")
            BigDecimal(later.fetch("follower_return")) if later.fetch("copied") >= MIN_COPIED
          end
          { "traders" => items.size, "measured" => returns.size, "follower_earned" => returns.count(&:positive?),
            "average_return" => returns.empty? ? nil : (returns.sum / returns.size).round(6).to_s("F") }
        end
        RULE.merge("selected" => side.call(selected), "confirmed" => judged.count { |item| item["passed"] }, "not_selected" => side.call(turned_down))
      end

      # A summary as one line of a log. A side nobody was measured on says so: "0 of 0 earned"
      # would read as a result. Pure.
      def self.line(summary)
        side = lambda do |part|
          next part.fetch("traders").to_s if part.fetch("traders").zero?
          next "#{part['traders']} (none with enough later copies to measure)" if part.fetch("measured").zero?
          "#{part['traders']} (#{part['follower_earned']} of #{part['measured']} measured earned later, average later return #{part['average_return']})"
        end
        "selected on the earlier part #{side.call(summary.fetch('selected'))}; not selected #{side.call(summary.fetch('not_selected'))}"
      end
    end
  end
end
