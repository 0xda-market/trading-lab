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
      # The later part keeps the limits of risk the earlier part has (LeadScreener::MAX_REJECTED_SHARE and
      # MAX_DRAWDOWN): a part that is in plus but could not be followed, or fell too deep, is no confirmation.
      MAX_REJECTED_SHARE = BigDecimal("0.3")
      MAX_DRAWDOWN = BigDecimal("0.2")
      # A few copies cannot show a small loss from no edge at all, and traders differ several times in how
      # much one copy moves the result (0.16% to 0.91% of the bank per copy in the first measurements), so
      # the later part removes a trader for a loss only when the mean result of its copies is below zero by
      # more than this many standard errors of that mean. With no edge at all a trader is then removed by
      # chance about one time in ten; a plain "must be in plus" removed about one in two.
      LOSS_STANDARD_ERRORS = BigDecimal("1.28")
      RULE = { "share" => "0.#{TENTHS}", "min_copied" => MIN_COPIED, "max_rejected_share" => MAX_REJECTED_SHARE.to_s("F"),
               "max_drawdown" => MAX_DRAWDOWN.to_s("F"), "loss_standard_errors" => LOSS_STANDARD_ERRORS.to_s("F") }.freeze
      # The reasons only the later part gives: a trader with one of them was selected by the earlier part.
      REASONS = %w[holdout_too_few holdout_not_replicable holdout_drawdown_too_deep holdout_loses].freeze

      # The mean result of one copy over its standard error: how many standard errors above zero (or
      # below, when negative) the later part's copies are. nil when every copy returned the same, where
      # there is no spread to measure. `result` is a CopyReplay result with its `trades`. Pure.
      def self.mean_t(result)
        pnls = result.fetch("trades").map { |trade| BigDecimal(trade.fetch("pnl")) }
        return nil if pnls.size < 2
        mean = pnls.sum / pnls.size
        variance = pnls.sum { |pnl| (pnl - mean)**2 } / (pnls.size - 1)
        return nil if variance.zero?
        mean / (variance.sqrt(20) / BigDecimal(pnls.size).sqrt(20))
      end

      # Why the later part removes a trader, or nil when it does not. It may only remove, never lift. `metrics`
      # are the later part's figures as the screener assesses them and `t` is `mean_t` of its result.
      # Too few copies say nothing; copies the stake could not follow or a fall past the limit are no
      # confirmation even in plus; and a loss counts only when it is clearly more than noise (above).
      def self.veto(metrics, t, mean)
        if metrics.fetch("copied") < MIN_COPIED then "holdout_too_few"
        elsif BigDecimal(metrics.fetch("rejected_share")) > MAX_REJECTED_SHARE then "holdout_not_replicable"
        elsif BigDecimal(metrics.fetch("max_drawdown")) > MAX_DRAWDOWN then "holdout_drawdown_too_deep"
        elsif t ? t < -LOSS_STANDARD_ERRORS : mean.negative? then "holdout_loses"
        end
      end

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
