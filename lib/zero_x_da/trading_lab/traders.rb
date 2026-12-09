# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require_relative "research_store"

module ZeroXDA
  module TradingLab
    # The lab's trader entity (migration 021), tied to no venue. A venue names a trader by its own
    # code (an identity); a source says what it last saw of the trader (a fact: a name, a picture).
    # `dto` is the one shape every consumer gets:
    #   { "id", "name", "avatar", "identities" => [{ "venue", "code" }] }
    # The name and the picture are the newest a source gave; nil when none did.
    module Traders
      S = ResearchStore::SCHEMA
      TOKEN = /\A[a-z][a-z0-9_-]{1,31}\z/

      module_function

      # The trader the venue knows by `code`, created with its identity the first time it is named.
      def identify(db, venue:, code:)
        raise ArgumentError, "venue is invalid" unless TOKEN.match?(venue.to_s)
        raise ArgumentError, "code is invalid" unless (1..64).cover?(code.to_s.size)
        # Two writers naming a new trader at once: the identity that lost the race links nothing, and
        # the trader is read back as the winner made it.
        row = db.exec_params(<<~SQL, [venue, code]).first
          WITH known AS (SELECT trader_id FROM #{S}.trader_identities WHERE venue = $1 AND external_code = $2),
          created AS (INSERT INTO #{S}.traders SELECT FROM (SELECT 1) one WHERE NOT EXISTS (SELECT 1 FROM known) RETURNING id),
          linked AS (INSERT INTO #{S}.trader_identities (venue, external_code, trader_id) SELECT $1, $2, id FROM created
                     ON CONFLICT (venue, external_code) DO NOTHING RETURNING trader_id)
          SELECT trader_id FROM known UNION ALL SELECT trader_id FROM linked
        SQL
        row ||= db.exec_params("SELECT trader_id FROM #{S}.trader_identities WHERE venue = $1 AND external_code = $2", [venue, code]).first
        row.fetch("trader_id").to_i
      end

      # What `source` saw of the trader at `seen_at`; an older fact never replaces a newer one.
      def remember(db, venue:, code:, source:, name:, avatar:, seen_at:)
        raise ArgumentError, "source is invalid" unless TOKEN.match?(source.to_s)
        name = name.to_s.strip[0, 64]
        name = nil if name.empty?
        return nil if name.nil? && avatar.nil?

        id = identify(db, venue: venue, code: code)
        db.exec_params(
          "INSERT INTO #{S}.trader_facts (trader_id, source, name, avatar_url, seen_at) VALUES ($1, $2, $3, $4, $5) " \
          "ON CONFLICT (trader_id, source) DO UPDATE SET name = EXCLUDED.name, avatar_url = EXCLUDED.avatar_url, seen_at = EXCLUDED.seen_at " \
          "WHERE #{S}.trader_facts.seen_at <= EXCLUDED.seen_at",
          [id, source, name, avatar, seen_at.utc.iso8601(6)]
        )
        id
      end

      # The entity for each of the venue's codes, keyed by code. A code no source has named yet gets
      # its entity now, so every card names the same trader the same way.
      def dto(db, venue:, codes:)
        codes = codes.uniq
        return {} if codes.empty?

        codes.each { |code| identify(db, venue: venue, code: code) }
        rows = db.exec_params(<<~SQL, [venue, "{#{codes.join(',')}}"]).to_a
          SELECT i.external_code AS code, t.id,
            (SELECT f.name FROM #{S}.trader_facts f WHERE f.trader_id = t.id AND f.name IS NOT NULL ORDER BY f.seen_at DESC, f.source LIMIT 1) AS name,
            (SELECT f.avatar_url FROM #{S}.trader_facts f WHERE f.trader_id = t.id AND f.avatar_url IS NOT NULL ORDER BY f.seen_at DESC, f.source LIMIT 1) AS avatar,
            (SELECT json_agg(json_build_object('venue', a.venue, 'code', a.external_code) ORDER BY a.venue, a.external_code)
               FROM #{S}.trader_identities a WHERE a.trader_id = t.id) AS identities
          FROM #{S}.trader_identities i JOIN #{S}.traders t ON t.id = i.trader_id
          WHERE i.venue = $1 AND i.external_code = ANY($2::text[])
        SQL
        rows.to_h do |row|
          [row.fetch("code"), { "id" => row.fetch("id"), "name" => row["name"], "avatar" => row["avatar"],
                                "identities" => JSON.parse(row.fetch("identities")) }]
        end
      end
    end
  end
end
