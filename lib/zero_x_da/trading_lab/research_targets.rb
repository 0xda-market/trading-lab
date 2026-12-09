# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "research_store"
require_relative "okx_lead_traders"
require_relative "lead_watch_notifications"
require_relative "lead_screen_store"

module ZeroXDA
  module TradingLab
    # Every trader the lab follows, kept in one place so that whoever polls OKX for it (the watcher
    # today, Prism's scheduler through the target list) reads the same set: the traders Market pinned,
    # then those people subscribed to, then the latest screening's best, then those with an open
    # position the paper bank took. Public codes only.
    class ResearchTargets
      S = ResearchStore::SCHEMA
      MAX = 200

      def initialize(store, subscribed: nil, screened: nil, outstanding: nil)
        @store = store
        @subscribed = subscribed || -> { LeadWatchNotifications.new(store).subscribed_traders.first(LeadWatchNotifications::MAX_SUBSCRIBED_TRADERS) }
        @screened = screened || -> { LeadScreenStore.new(store).chosen(limit: 10) }
        @outstanding = outstanding || -> { LeadScreenStore.new(store).outstanding_traders }
      end

      def pinned
        @store.with do |db|
          db.exec("SELECT unique_code FROM #{S}.lead_watch_pinned ORDER BY created_at, unique_code").map { |row| row.fetch("unique_code") }
        end
      end

      def all
        (pinned + @subscribed.call + @screened.call + @outstanding.call).map(&:to_s)
          .select { |code| OkxLeadTraders::UNIQUE_CODE.match?(code) }.uniq.first(MAX)
      end
    end
  end
end
