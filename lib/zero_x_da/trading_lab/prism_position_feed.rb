# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "net/http"
require_relative "lead_watch_store"

module ZeroXDA
  module TradingLab
    class PrismPositionFeed < LeadWatchStore
      # A failed read is retried after `pause` seconds; with `once` it is raised.
      TRANSIENT = [IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, JSON::ParserError, ResearchStore::Unavailable].freeze

      def run(url:, token:, once:, stop:, pause: 5)
        uri = URI.parse(url)
        raise ArgumentError, "invalid Prism feed configuration" unless uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo && !token.empty?
        until stop.call
          begin
            after = @store.with { |db| db.exec("SELECT seq FROM #{S}.prism_position_cursor").first.fetch("seq").to_i }
            request = Net::HTTP::Post.new(uri)
            request["Authorization"] = "Bearer #{token}"
            request["Content-Type"] = "application/json"
            request.body = JSON.generate(after: after, limit: 10)
            body = +""
            Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 15) do |http|
              http.request(request) do |response|
                raise IOError, "Prism position feed HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
                response.read_body do |chunk|
                  raise IOError, "oversized position feed" if chunk.bytesize + body.bytesize > 1_048_576
                  body << chunk
                end
              end
            end
            page = JSON.parse(body)
            consume(after, page)
            break if once
            sleep pause unless page.fetch("more")
          rescue *TRANSIENT => error
            raise if once
            warn("prism position feed unavailable: #{error.class}")
            sleep pause
          end
        end
      end

      def consume(after, page)
        cursor = page.fetch("next_after")
        rows = page.fetch("events")
        raise ArgumentError, "invalid feed page" unless cursor.is_a?(Integer) && cursor >= after && rows.is_a?(Array) && rows.size <= 10 &&
          [true, false].include?(page["more"]) && (!page["more"] || cursor > after)
        @store.with do |db|
          db.transaction do
            next unless db.exec("SELECT seq FROM #{S}.prism_position_cursor FOR UPDATE").first.fetch("seq").to_i == after
            last = after
            rows.each do |row|
              seq = row.fetch("seq")
              raise ArgumentError, "unordered feed" unless seq.is_a?(Integer) && last < seq && seq <= cursor
              project(db, row)
              last = seq
            end
            db.exec_params("UPDATE #{S}.prism_position_cursor SET seq = $1", [cursor])
          end
        end
      end

      private

      def project(db, row)
        facts = row.fetch("body")
        code, id = facts.values_at("trader", "position_id")
        raise ArgumentError, "invalid position" unless facts["venue"] == "OKX" && row.fetch("subject") == "okx/#{code}/#{id}" &&
          OkxLeadTraders::UNIQUE_CODE.match?(code) && /\A\d{1,24}\z/.match?(id)
        at = Time.iso8601(facts.fetch("observed_at")).utc
        stamp = at.iso8601(6)
        db.exec_params("SELECT pg_advisory_xact_lock(hashtext($1))", ["lead_watch:#{code}"])
        existing = db.exec_params("SELECT * FROM #{S}.lead_position_states WHERE unique_code=$1 AND sub_position_id=$2", [code, id]).first
        return if existing && (existing["status"] == "closed" || Time.parse(existing.fetch("last_seen_at")) > at)
        db.exec_params("INSERT INTO #{S}.lead_watch_targets VALUES ($1,$2) ON CONFLICT DO NOTHING", [code, stamp])
        size = facts["size"] && BigDecimal(facts["size"])
        side = facts["side"]
        side = size && !size.zero? ? (size.negative? ? "short" : "long") : nil if side == "net"
        position = facts.merge("sub_position_id" => id, "size" => size&.abs&.to_s("F"), "side" => side, "hidden" => facts["instrument"].nil?,
                               "opened_at" => exchange_time(facts["opened_at_ms"]))
        previous = facts["previous_complete_at"]
        kind = case row.fetch("event")
               when "issued" then existing ? "seen" : (previous ? "opened" : "baseline")
               when "superseded" then existing && existing["hidden"] == "t" && !position["hidden"] ? "revealed" : "updated"
               when "resolved" then "closed"
               else raise ArgumentError, "unsupported lifecycle event"
               end
        values = position_row(position).merge("unique_code" => code, "observed_at" => stamp, "previous_read_at" => previous, "kind" => kind,
                                              "previous_size" => (existing["size"] if existing && kind == "updated"))
        if kind == "closed"
          values.merge!("exchange_closed_at" => exchange_time(facts.fetch("closed_at_ms")), "close_price" => facts["close_price"])
        end
        event_id = insert(db, values)
        refresh(db, code, position, stamp, event_id)
        if kind == "closed"
          db.exec_params("UPDATE #{S}.lead_position_states SET status='closed', disappeared_at=$3, close_confirmed_at=$3, exchange_closed_at=$4, close_price=$5 WHERE unique_code=$1 AND sub_position_id=$2",
                         [code, id, stamp, values["exchange_closed_at"], values["close_price"]])
          queue_close(db, code, values.merge("id" => event_id), at)
        else
          LeadWatchNotifications.enqueue(db, values, event_id: event_id, observed_at: at, previous_read_at: previous)
        end
      end

      def exchange_time(ms)
        Time.at(Rational(ms, 1000)).utc.iso8601(3) if ms
      end
    end
  end
end
