# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require "uri"
require_relative "okx_lead_traders"

module ZeroXDA
  module TradingLab
    # Read-only preview artifact. Rank only the supplied cohort and only documented
    # realized results in a complete first page of the public candidate's history.
    class WeeklyDigest
      MAX_TRADERS = 10
      MAX_NEWS = 3
      WEEK = 7 * 86_400

      def initialize(leaders:)
        @leaders = leaders
      end

      def call(codes:, ends_at:, news: [])
        unless (1..MAX_TRADERS).cover?(codes.size) && codes.uniq == codes &&
               codes.all? { |code| code.is_a?(String) && OkxLeadTraders::UNIQUE_CODE.match?(code) }
          raise ArgumentError, "expected 1..#{MAX_TRADERS} distinct OKX trader codes"
        end
        through = ends_at.getutc
        from = through - WEEK
        sources = news_items(news, from, through)
        omitted = []
        observed = codes.filter_map { |code| trader(code, from, through, omitted) }
        rank = observed.sort_by { |row| [-BigDecimal(row.fetch("pnl_usdt")), row.fetch("unique_code")] }
        { "schema_version" => "prism.trading-weekly-digest.v1", "window" => { "from" => from.iso8601(3), "to" => through.iso8601(3) },
          "source" => "okx_public_closed_swap_positions", "candidates" => codes.size,
          "traders" => rank.select { |row| BigDecimal(row.fetch("pnl_usdt")).positive? }.first(3),
          "omitted_traders" => omitted, "news" => sources }
      end

      private

      def trader(code, from, through, omitted)
        history = @leaders.position_history(code, max_pages: 1, include_realized: true)
        unless history.fetch("coverage").fetch("pagination") == "exhausted"
          omitted << { "unique_code" => code, "reason" => "partial_history" }
          return
        end
        closed = history.fetch("closes").select do |row|
          (from.to_r * 1000) <= row.fetch("closed_at_ms") && row.fetch("closed_at_ms") < (through.to_r * 1000)
        end
        if closed.any? { |row| row["pnl_usdt"].nil? }
          omitted << { "unique_code" => code, "reason" => "missing_pnl" }
          return
        end
        return if closed.empty?

        { "unique_code" => code, "closed_count" => closed.size,
          "pnl_usdt" => closed.sum { |row| BigDecimal(row.fetch("pnl_usdt")) }.to_s("F") }
      rescue OkxLeadTraders::RateLimited
        raise
      rescue OkxLeadTraders::Error
        omitted << { "unique_code" => code, "reason" => "upstream_unavailable" }
        nil
      end

      def news_items(news, from, through)
        unless news.is_a?(Array) && news.size <= MAX_NEWS
          raise ArgumentError, "expected up to #{MAX_NEWS} reviewed news items"
        end
        urls = {}
        news.map do |item|
          unless item.is_a?(Hash) && item.keys.sort == %w[published_at title url] &&
                 item.values.all? { |value| value.is_a?(String) }
            raise ArgumentError, "news needs title, HTTPS URL and published_at"
          end
          title = item.fetch("title").strip
          url = URI.parse(item.fetch("url"))
          published = item.fetch("published_at")
          raise ArgumentError, "news published_at needs a UTC offset" unless published.match?(/(?:Z|[+-]\d{2}:\d{2})\z/)
          time = Time.iso8601(published).utc
          if title.empty? || title.length > 160 || title.match?(/[[:cntrl:]]/) ||
             !url.is_a?(URI::HTTPS) || url.host.to_s.empty? || url.userinfo || url.to_s.length > 500 ||
             urls[url.to_s] || time < from || time >= through
            raise ArgumentError, "invalid, duplicate or out-of-window news item"
          end
          urls[url.to_s] = true
          { "title" => title, "url" => url.to_s, "published_at" => time.iso8601(3) }
        end.sort_by { |item| [item.fetch("published_at"), item.fetch("url")] }.reverse
      rescue URI::InvalidURIError => error
        raise ArgumentError, error.message
      end
    end
  end
end
