# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require "uri"
require_relative "okx_lead_traders"

module ZeroXDA
  module TradingLab
    # Read-only preview artifact (prism.trading-weekly-digest.v2). The cohort comes from OKX's
    # leaderboards unless codes are given. The best are ranked by OKX's own seven-day return,
    # which does not depend on how much history can be paged; the most active by positions
    # closed in the window, counted as a lower bound when the public history was not read to its end.
    class WeeklyDigest
      MAX_COHORT = 50
      LEADERBOARD_SORTS = %w[pnl_ratio pnl overview].freeze
      LEADERBOARD_LIMIT = 20
      SHOWN = 3
      MAX_NEWS = 3
      WEEK = 7 * 86_400

      def initialize(leaders:)
        @leaders = leaders
      end

      def call(ends_at:, codes: nil, news: [])
        codes = codes.nil? || codes.empty? ? leaderboard_cohort : validated(codes)
        through = ends_at.getutc
        from = through - WEEK
        sources = news_items(news, from, through)
        readings = codes.map { |code| reading(code, from, through) }
        { "schema_version" => "prism.trading-weekly-digest.v2", "source" => "okx_public_lead_traders",
          "window" => { "from" => from.iso8601(3), "to" => through.iso8601(3) },
          "cohort" => codes.size, "unavailable" => readings.count { |row| unavailable?(row) },
          "best" => best(readings), "active" => active(readings), "news" => sources }
      end

      private

      def leaderboard_cohort
        codes = LEADERBOARD_SORTS.flat_map do |sort|
          @leaders.ranks("sort" => sort, "limit" => LEADERBOARD_LIMIT.to_s).fetch("traders").map { |row| row.fetch("unique_code") }
        end
        codes.uniq.first(MAX_COHORT)
      end

      def validated(codes)
        unless (1..MAX_COHORT).cover?(codes.size) && codes.uniq == codes &&
               codes.all? { |code| code.is_a?(String) && OkxLeadTraders::UNIQUE_CODE.match?(code) }
          raise ArgumentError, "expected 1..#{MAX_COHORT} distinct OKX trader codes"
        end
        codes
      end

      # Each part is nil when OKX gave none: some traders publish a return but hide their positions.
      # A rate limit aborts the whole issue.
      def reading(code, from, through)
        { "code" => code, "return" => seven_day_return(code, through) }.merge(closes(code, from, through))
      end

      def unavailable?(reading)
        reading["return"].nil? && reading["closed"].nil?
      end

      def seven_day_return(code, through)
        result = @leaders.seven_day_return(code)
        result if result && Time.iso8601(result.fetch("as_of")) <= through
      rescue OkxLeadTraders::RateLimited
        raise
      rescue OkxLeadTraders::Error
        nil
      end

      def closes(code, from, through)
        history = @leaders.position_history(code, max_pages: OkxLeadTraders::MAX_POSITION_PAGES)
        closed = history.fetch("closes").count do |row|
          (from.to_r * 1000) <= row.fetch("closed_at_ms") && row.fetch("closed_at_ms") < (through.to_r * 1000)
        end
        { "closed" => closed, "complete" => history.fetch("coverage").fetch("pagination") == "exhausted" }
      rescue OkxLeadTraders::RateLimited
        raise
      rescue OkxLeadTraders::Error
        { "closed" => nil }
      end

      def best(readings)
        ranked = readings.select { |row| row["return"] && BigDecimal(row["return"].fetch("pnl_ratio")).positive? }
        ranked.sort_by { |row| [-BigDecimal(row["return"].fetch("pnl_ratio")), row["code"]] }.first(SHOWN).map do |row|
          { "unique_code" => row["code"], "pnl_ratio" => row["return"].fetch("pnl_ratio"),
            "pnl_usdt" => row["return"].fetch("pnl"), "as_of" => row["return"].fetch("as_of") }
        end
      end

      def active(readings)
        ranked = readings.select { |row| row["closed"]&.positive? }
        ranked.sort_by { |row| [-row["closed"], row["complete"] ? 0 : 1, row["code"]] }.first(SHOWN).map do |row|
          { "unique_code" => row["code"], "closed_count" => row["closed"], "complete" => row["complete"] }
        end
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
