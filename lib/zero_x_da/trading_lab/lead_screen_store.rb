# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "research_store"
require_relative "lead_holdout"

module ZeroXDA
  module TradingLab
    # Where screenings are kept, and what the latest one chose.
    class LeadScreenStore
      S = ResearchStore::SCHEMA
      MAX_LIMIT = 100

      def initialize(store)
        @store = store
      end

      # Writes one screening and all its results in one transaction. Returns its id.
      def record(screening)
        results = screening.fetch("results")
        @store.with do |db|
          db.transaction do
            id = Integer(db.exec_params(
              "INSERT INTO #{S}.lead_screenings (started_at, finished_at, options, candidates, passed) VALUES ($1, $2, $3::jsonb, $4, $5) RETURNING id",
              [screening.fetch("started_at").utc.iso8601(6), screening.fetch("finished_at").utc.iso8601(6), JSON.generate(screening.fetch("options")),
               results.size, results.count { |item| item["passed"] }]
            ).first.fetch("id"), 10)
            results.each do |item|
              db.exec_params(
                "INSERT INTO #{S}.lead_screening_results (screening_id, unique_code, nickname, passed, rank, reason, score, metrics) " \
                "VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb)",
                [id, item.fetch("unique_code"), item.fetch("nickname"), item.fetch("passed") ? "t" : "f", item["rank"], item["reason"], item["score"],
                 JSON.generate(item.fetch("metrics"))]
              )
              remember_profile(db, item, screening.fetch("finished_at"))
            end
            id
          end
        end
      end

      # What OKX showed of a trader at this screening replaces what was kept: names and pictures change.
      def remember_profile(db, item, seen_at)
        nickname = item.fetch("nickname").to_s.strip
        avatar = item["avatar_url"]
        return if nickname.empty? && avatar.nil?

        db.exec_params(
          "INSERT INTO #{S}.trader_profiles (unique_code, nickname, avatar_url, seen_at) VALUES ($1, $2, $3, $4) " \
          "ON CONFLICT (unique_code) DO UPDATE SET nickname = EXCLUDED.nickname, avatar_url = EXCLUDED.avatar_url, seen_at = EXCLUDED.seen_at " \
          "WHERE #{S}.trader_profiles.seen_at <= EXCLUDED.seen_at",
          [item.fetch("unique_code"), nickname.empty? ? nil : nickname, avatar, seen_at.utc.iso8601(6)]
        )
      end

      # The latest screening with its traders, those that passed first by rank; nil before the first.
      # `holdout` sums up every trader of the screening, whatever the limit (LeadHoldout.summary).
      def latest(limit: MAX_LIMIT)
        raise ArgumentError, "limit must be 1..#{MAX_LIMIT}" unless limit.is_a?(Integer) && (1..MAX_LIMIT).cover?(limit)
        @store.with do |db|
          screening = db.exec_params("SELECT id, started_at, finished_at, options, candidates, passed FROM #{S}.lead_screenings ORDER BY id DESC LIMIT 1", []).first
          next nil unless screening
          results = db.exec_params(
            "SELECT unique_code, nickname, passed, rank, reason, score, metrics FROM #{S}.lead_screening_results WHERE screening_id = $1 " \
            "ORDER BY passed DESC, rank NULLS LAST, unique_code", [screening.fetch("id")]
          ).map { |row| row.merge("passed" => row["passed"] == "t", "rank" => row["rank"] && Integer(row["rank"], 10), "metrics" => JSON.parse(row["metrics"])) }
          screening.merge("id" => Integer(screening.fetch("id"), 10), "options" => JSON.parse(screening.fetch("options")),
                          "candidates" => Integer(screening.fetch("candidates"), 10), "passed" => Integer(screening.fetch("passed"), 10),
                          "holdout" => LeadHoldout.summary(results), "results" => results.first(limit))
        end
      end

      # Keep observing eligible positions after rotation until their lifecycle is settled.
      def outstanding_traders
        @store.with do |db|
          db.exec(<<~SQL).map { |row| row.fetch("unique_code") }
            SELECT DISTINCT o.unique_code
            FROM #{S}.lead_position_states st
            JOIN #{S}.lead_position_events o USING (unique_code, sub_position_id)
            JOIN LATERAL (SELECT id FROM #{S}.lead_screenings WHERE finished_at <= o.observed_at ORDER BY id DESC LIMIT 1) sc ON true
            JOIN #{S}.lead_screening_results r ON r.screening_id = sc.id AND r.unique_code = o.unique_code AND r.passed
            WHERE o.kind = 'opened' AND st.status IN ('open', 'close_pending')
              AND EXISTS (SELECT 1 FROM #{S}.paper_banks b WHERE b.started_at <= o.observed_at AND b.chosen >= r.rank)
            ORDER BY o.unique_code
          SQL
        end
      end

      # Codes of the best traders of the latest screening, best first: what the watcher adds to its list.
      def chosen(limit:)
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code FROM #{S}.lead_screening_results WHERE passed AND screening_id = (SELECT max(id) FROM #{S}.lead_screenings) " \
            "ORDER BY rank LIMIT $1", [limit]
          ).map { |row| row.fetch("unique_code") }
        end
      end
    end
  end
end
