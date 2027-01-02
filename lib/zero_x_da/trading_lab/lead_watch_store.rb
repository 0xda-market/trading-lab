# © 2026–2027 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "research_store"
require_relative "lead_watch_notifications"
require_relative "lead_trader_score"
require_relative "subscription_replay"

module ZeroXDA
  module TradingLab
    # What the watcher saw change in lead traders' open positions, how late it saw it and how
    # healthy each observation is. The events are append-only: an alert and its timing stay evidence.
    #
    # All position publishers serialize their database transactions before allocating IDs.
    class LeadWatchStore
      S = ResearchStore::SCHEMA
      KINDS = %w[baseline opened seen disappeared updated revealed closed].freeze
      # What a position's latest confirmed state says: listed by the watcher; gone from its reads
      # and waiting for the closed history; found there; or never found there in time.
      STATUSES = %w[open close_pending closed close_unconfirmed].freeze
      # A position must be missing from this many consecutive complete reads before it counts
      # as disappeared, so one odd response cannot invent a disappearance and a later "opening".
      CONFIRM_MISSES = 2
      MAX_LIMIT = 200
      MAX_ERROR_CHARACTERS = 200
      COLUMNS = %w[unique_code sub_position_id kind observed_at previous_read_at exchange_opened_at hidden instrument side leverage
                   open_price size margin mark_price unrealized_pnl previous_size exchange_closed_at close_price].freeze
      DETAILS = %w[hidden instrument side leverage open_price size margin exchange_opened_at].freeze
      STATE_DETAILS = %w[instrument side leverage open_price size margin exchange_opened_at].freeze

      # Which events one read of a trader's open positions produces. Pure: `open_ids` are the
      # ids currently believed open, `ever_ids` every id ever recorded for the trader and
      # `misses` the caller's count of consecutive complete reads without an id. `known` maps an
      # open id to what was last recorded for it ("hidden", "size"), so a listed position whose
      # details OKX now shows is `revealed` and one whose size changed is `updated`.
      # Returns [[kind, position_or_id_hash], ...] and the new miss counts.
      def self.plan(positions:, open_ids:, ever_ids:, first_sight:, complete:, misses:, known: {}, confirm: CONFIRM_MISSES)
        counts = misses.dup
        events = []
        observed = positions.map { |position| position.fetch("sub_position_id") }
        positions.each do |position|
          id = position.fetch("sub_position_id")
          counts.delete(id)
          if open_ids.include?(id)
            change = change(known[id], position)
            events << change if change
            next
          end
          kind = if ever_ids.include?(id) then "seen"
                 elsif first_sight then "baseline"
                 else "opened"
                 end
          events << [kind, position]
        end
        if complete
          (open_ids - observed).each do |id|
            counts[id] = counts.fetch(id, 0) + 1
            next if counts[id] < confirm
            counts.delete(id)
            events << ["disappeared", { "sub_position_id" => id }]
          end
        end
        [events, counts]
      end

      # A known position read again: details that were hidden and are now shown, or a size that is
      # no longer the one recorded. A size OKX hides is unknown, never a change.
      def self.change(last, position)
        return nil if last.nil?
        hidden_before = [true, "t"].include?(last["hidden"])
        return ["revealed", position] if hidden_before && !position.fetch("hidden")
        before = last["size"]
        now = position["size"]
        return nil if before.nil? || now.nil? || BigDecimal(before.to_s) == BigDecimal(now.to_s)
        ["updated", position.merge("previous_size" => BigDecimal(before.to_s).to_s("F"))]
      end

      def initialize(store)
        @store = store
      end

      # Applies one read of `unique_code`'s open positions at `observed_at` and returns the
      # events it recorded. `misses` is updated only once the rows are committed. A complete
      # read refreshes the trader's status; every event carries the trader's previous complete
      # read, so a discovery made after a blind period can be told from a fresh one.
      def observe(unique_code, positions, observed_at, complete:, misses:)
        at = observed_at.utc.iso8601(6)
        recorded = nil
        counts = nil
        @store.with do |db|
          publication_transaction(db) do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext($1))", ["lead_watch:#{unique_code}"])
            first_sight = !db.exec_params(
              "INSERT INTO #{S}.lead_watch_targets (unique_code, baselined_at) VALUES ($1, $2) ON CONFLICT DO NOTHING RETURNING unique_code",
              [unique_code, at]
            ).ntuples.zero?
            previous = db.exec_params("SELECT last_complete_read_at FROM #{S}.lead_watch_status WHERE unique_code = $1", [unique_code]).first&.fetch("last_complete_read_at")
            latest = db.exec_params(
              "SELECT DISTINCT ON (sub_position_id) id, sub_position_id, kind, hidden, instrument, side, leverage, open_price, size, margin, " \
              "exchange_opened_at FROM #{S}.lead_position_events WHERE unique_code = $1 ORDER BY sub_position_id, id DESC", [unique_code]
            ).to_h { |row| [row["sub_position_id"], row] }
            open_ids = latest.reject { |_, row| %w[disappeared closed].include?(row["kind"]) }.keys
            events, counts = self.class.plan(positions: positions, open_ids: open_ids, ever_ids: latest.keys, first_sight: first_sight,
                                             complete: complete, misses: misses, known: latest.slice(*open_ids))
            event_ids = {}
            recorded = events.map do |kind, subject|
              row = kind == "disappeared" ? gone_row(latest.fetch(subject["sub_position_id"])) : position_row(subject)
              row.merge("unique_code" => unique_code, "kind" => kind, "observed_at" => at, "previous_read_at" => previous).tap do |values|
                id = insert(db, values)
                values["id"] = id
                event_ids[values.fetch("sub_position_id")] = id
                mark_gone(db, unique_code, values.fetch("sub_position_id"), at, id) if kind == "disappeared"
                # An opening and its notifications commit together, or neither does.
                LeadWatchNotifications.enqueue(db, values, event_id: id, observed_at: observed_at.utc, previous_read_at: previous)
              end
            end
            positions.each do |position|
              id = position.fetch("sub_position_id")
              refresh(db, unique_code, position, at, event_ids.fetch(id) { Integer(latest.fetch(id).fetch("id"), 10) })
            end
            if complete
              touch(db, unique_code, at, "ok", complete_read_at: at, open_positions: positions.size)
            else
              touch(db, unique_code, at, "full_page")
            end
          end
        end
        misses.replace(counts)
        recorded
      end

      # Tells every current subscriber of `unique_code` that the trader is on a losing streak. A
      # streak is queued once per owner however long it grows: it is identified by the close that
      # ended the streak before it. Returns how many notifications were queued.
      def queue_loss_streak(unique_code, streak, at)
        @store.with do |db|
          db.transaction do
            LeadWatchNotifications.queue(
              db, kind: "loss_streak", unique_code: unique_code, at: at.utc, to: :subscribers,
                  dedupe_key: "loss_streak:#{unique_code}:#{streak.fetch('after') || 'start'}", payload: streak
            )
          end
        end
      end

      # Keeps the quote of each event's contract as read right after the event: `quotes` maps an
      # event id to [instrument, quote] where quote is an OkxQuotes answer. `fallback_at` stands for
      # the fetch time of a quote OKX could not be asked for. An event already quoted keeps its quote.
      def record_quotes(quotes, fallback_at:)
        return 0 if quotes.empty?
        @store.with do |db|
          quotes.sum do |event_id, (instrument, quote)|
            db.exec_params(
              "INSERT INTO #{S}.lead_event_quotes (event_id, instrument, status, reason, last, bid, ask, exchange_updated_at, fetched_at) " \
              "VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) ON CONFLICT (event_id) DO NOTHING",
              [event_id, instrument, quote.fetch("status"), quote["reason"]&.slice(0, 40), quote["last"], quote["bid"], quote["ask"],
               quote["exchange_updated_at"], quote["fetched_at"] || fallback_at.utc.iso8601(6)]
            ).cmd_tuples
          end
        end
      end

      # How successful following `unique_code` has been (LeadTraderScore over the trades the lab saw
      # open live and OKX confirmed closed), with the trader's stakes open right now.
      def scorecard(unique_code)
        trades, open = @store.with do |db|
          [trades(db, unique_code),
           db.exec_params("SELECT sub_position_id, hidden, instrument, side, leverage, open_price, size, margin, mark_price, unrealized_pnl, " \
                          "exchange_opened_at, last_seen_at FROM #{S}.lead_position_states WHERE unique_code = $1 AND status = 'open' " \
                          "ORDER BY first_seen_at, sub_position_id::numeric", [unique_code]).to_a]
        end
        { "unique_code" => unique_code }.merge(LeadTraderScore.score(trades)).merge("open_positions" => open)
      end

      TRADE_PERIODS = { "7d" => 7, "30d" => 30, "90d" => 90 }.freeze
      TRADES_PAGE = 20

      # One page of `unique_code`'s closed trades the lab saw open live (with a known instrument and side),
      # newest close first, with each trade's result and the aggregate of every trade the filter admits
      # (not only this page).
      # `instrument` is an OKX instrument ("MU-USDT-SWAP") or its base ("MU"); `side` is long or short;
      # `since` one of TRADE_PERIODS, counted back from `now` by OKX's close time. `before` is the
      # `next_before` of the previous page: the page then continues with strictly older closes, so a
      # trade closed in between is neither repeated nor slipped into the middle.
      def trades_page(unique_code, now:, instrument: nil, side: nil, since: nil, before: nil, limit: TRADES_PAGE)
        rows = @store.with do |db|
          sql, params = filtered_trades_sql(unique_code, instrument, side, since && now - TRADE_PERIODS.fetch(since) * 86_400)
          db.exec_params(sql, params).map { |row| trade(row) }
        end
        score = LeadTraderScore.score(rows)
        fee = BigDecimal(LeadTraderScore::FEE_BPS.to_s) / 10_000
        newest = rows.map { |row| row.merge(LeadTraderScore.outcome(row, fee)) }.reverse
        newest = newest.select { |row| (trade_cursor(row) <=> before) == -1 } if before
        page = newest.first(limit)
        follower = score.fetch("follower")
        {
          "schema_version" => "trading-lab.trader-trades.v1", "venue" => "OKX", "trader_code" => unique_code,
          "filter" => { "instrument" => instrument, "side" => side, "since" => since },
          "observed_at" => now.utc.iso8601(6),
          "summary" => { "trades_closed" => score.fetch("trades_closed"), "trades_measured" => score.fetch("trades_measured"),
                         "wins" => follower["wins"], "losses" => follower["losses"], "hit_rate" => follower["hit_rate"],
                         "average_return" => follower["average_return"], "total_return" => follower["total_return"],
                         "trader_average_return" => score.dig("leader", "average_return") },
          "trades" => page.map { |row| page_trade(row) },
          "next_before" => newest.size > limit ? format_cursor(trade_cursor(page.last)) : nil
        }
      end

      # A page cursor: OKX's close time in microseconds and the position id, both digits.
      def self.parse_trade_cursor(text)
        match = /\A([0-9]{1,20})-([0-9]{1,24})\z/.match(text.to_s) or raise ArgumentError, "invalid before"
        [Integer(match[1], 10), Integer(match[2], 10)]
      end

      def replay_frames(code, budget, from, to)
        sql = TRADES_SQL.sub("ORDER BY s.exchange_closed_at",
                             "AND o.observed_at >= $2 AND d.observed_at <= $3 ORDER BY s.exchange_closed_at")
        rows = @store.with do |db|
          db.exec_params(sql, [code, from.iso8601(6), to.iso8601(6)]).map { |row| trade(row) }
        end
        { "frames" => SubscriptionReplay.frames(rows, budget, from, to),
          "curve" => SubscriptionReplay.frames(rows, budget, from, to, uniform: true).map do |frame|
            balance = frame.fetch("allocated").values.sum(BigDecimal(frame.fetch("cash"))) { |value| BigDecimal(value) }
            { "at" => frame.fetch("at"), "follower_balance" => balance.to_s("F"), "leader_balance" => frame.fetch("leader_balance") }
          end }
      end

      # The compact verdict of `unique_code` for a notification (see LeadTraderScore.summary).
      def record_summary(unique_code)
        @store.with { |db| record_summary_in(db, unique_code) }
      end

      # The same, on a connection the caller already holds (the store's one connection is not re-entrant).
      def record_summary_in(db, unique_code)
        LeadTraderScore.summary(LeadTraderScore.score(trades(db, unique_code)))
      end

      # Positions of `unique_code` gone from its reads whose close is not confirmed yet, with the
      # lab's time of the disappearance: {sub_position_id => Time}.
      def pending_closes(unique_code)
        @store.with do |db|
          db.exec_params("SELECT sub_position_id, disappeared_at FROM #{S}.lead_position_states WHERE unique_code = $1 AND status = 'close_pending' " \
                         "ORDER BY disappeared_at, sub_position_id::numeric", [unique_code]).to_h do |row|
            [row.fetch("sub_position_id"), Time.parse(row.fetch("disappeared_at")).utc]
          end
        end
      end

      # The closed history listed a pending position: records a `closed` event with OKX's close time
      # and, when OKX gave one, its average close price, and moves the state to `closed`. `close` is
      # a row of OkxLeadTraders#position_history's "closes". Returns the event, or nil when the
      # position is no longer pending (listed again, or confirmed already).
      def confirm_close(unique_code, close, at)
        stamp = at.utc.iso8601(6)
        id = close.fetch("sub_position_id")
        @store.with do |db|
          publication_transaction(db) do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext($1))", ["lead_watch:#{unique_code}"])
            state = db.exec_params("SELECT * FROM #{S}.lead_position_states WHERE unique_code = $1 AND sub_position_id = $2 AND status = 'close_pending'",
                                   [unique_code, id]).first
            next nil unless state
            previous = db.exec_params("SELECT last_complete_read_at FROM #{S}.lead_watch_status WHERE unique_code = $1", [unique_code]).first&.fetch("last_complete_read_at")
            values = gone_row(state).merge("unique_code" => unique_code, "kind" => "closed", "observed_at" => stamp, "previous_read_at" => previous,
                                           "exchange_closed_at" => close.fetch("closed_at"), "close_price" => close["close_price"])
            event_id = insert(db, values)
            db.exec_params(
              "UPDATE #{S}.lead_position_states SET status = 'closed', exchange_closed_at = $3, close_price = $4, close_confirmed_at = $5, " \
              "last_event_id = $6, changed_at = $5 WHERE unique_code = $1 AND sub_position_id = $2",
              [unique_code, id, values["exchange_closed_at"], values["close_price"], stamp, event_id]
            )
            queue_close(db, unique_code, values.merge("id" => event_id, "leverage" => state["leverage"], "margin" => state["margin"], "size" => state["size"],
                                                      "open_price" => state["open_price"]), at.utc)
            values.merge("id" => event_id)
          end
        end
      end

      # A confirmed close is told to the trader's subscribers when it is recent and readable.
      def queue_close(db, unique_code, values, observed_at)
        eligible, = LeadWatchNotifications.closing_eligible(values, observed_at: observed_at)
        return 0 unless eligible
        LeadWatchNotifications.queue(db, kind: "closed", unique_code: unique_code, dedupe_key: "closed:#{values.fetch('id')}", at: observed_at,
                                         event_id: values.fetch("id"), to: :subscribers, payload: close_payload(db, unique_code, values, observed_at))
      end

      # The closed history never listed a pending position in time: nothing about its close is
      # claimed. Returns whether the state changed.
      def give_up_close(unique_code, sub_position_id, at)
        stamp = at.utc.iso8601(6)
        @store.with do |db|
          db.exec_params("UPDATE #{S}.lead_position_states SET status = 'close_unconfirmed', changed_at = $3 " \
                         "WHERE unique_code = $1 AND sub_position_id = $2 AND status = 'close_pending'", [unique_code, sub_position_id, stamp]).cmd_tuples == 1
        end
      end

      # A read that failed records no event, only that the attempt happened and why it failed.
      def record_failure(unique_code, attempted_at, message)
        @store.with { |db| touch(db, unique_code, attempted_at.utc.iso8601(6), "error", error: message.to_s[0, MAX_ERROR_CHARACTERS]) }
      end

      # A trader whose page was full: read, but not completely, so not counted as an observation.
      def record_full_page(unique_code, attempted_at)
        @store.with { |db| touch(db, unique_code, attempted_at.utc.iso8601(6), "full_page") }
      end

      # Events with id greater than `after`, oldest first: a consumer keeps the last id it handled.
      # `detection_lag_seconds` is how late an opening was seen (can be negative if the exchange's
      # time is ahead of the lab's clock); `discovery_gap_seconds` is how long the trader had gone
      # unread before this event.
      def events(after: 0, limit: 100, unique_code: nil, kind: nil)
        raise ArgumentError, "limit must be 1..#{MAX_LIMIT}" unless limit.is_a?(Integer) && (1..MAX_LIMIT).cover?(limit)
        raise ArgumentError, "kind must be one of #{KINDS.join(', ')}" unless kind.nil? || KINDS.include?(kind)
        filters = ["id > $1"]
        values = [after]
        { "unique_code" => unique_code, "kind" => kind }.each do |column, value|
          next if value.nil?
          values << value
          filters << "#{column} = $#{values.size}"
        end
        values << limit
        @store.with do |db|
          db.exec_params(
            "SELECT id, unique_code, sub_position_id, kind, observed_at, previous_read_at, exchange_opened_at, hidden, instrument, side, " \
            "leverage, open_price, size, previous_size, margin, mark_price, unrealized_pnl, exchange_closed_at, close_price, " \
            "CASE WHEN kind = 'opened' AND exchange_opened_at IS NOT NULL THEN round(EXTRACT(EPOCH FROM observed_at - exchange_opened_at)::numeric, 3) END AS detection_lag_seconds, " \
            "CASE WHEN previous_read_at IS NOT NULL THEN round(EXTRACT(EPOCH FROM observed_at - previous_read_at)::numeric, 3) END AS discovery_gap_seconds " \
            "FROM #{S}.lead_position_events WHERE #{filters.join(' AND ')} ORDER BY id LIMIT $#{values.size}", values
          ).to_a
        end
      end

      # The latest confirmed state of each known position, per trader in the order they were first
      # seen. `last_seen_age_seconds` is how old the last listing is at `now`, so a state that has
      # not been confirmed for a while reads as such.
      def positions(unique_code: nil, status: nil, limit: 100, now: Time.now.utc)
        raise ArgumentError, "limit must be 1..#{MAX_LIMIT}" unless limit.is_a?(Integer) && (1..MAX_LIMIT).cover?(limit)
        raise ArgumentError, "status must be one of #{STATUSES.join(', ')}" unless status.nil? || STATUSES.include?(status)
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, sub_position_id, status, hidden, instrument, side, leverage, open_price, size, margin, mark_price, " \
            "unrealized_pnl, exchange_opened_at, first_seen_at, last_seen_at, details_seen_at, disappeared_at, exchange_closed_at, close_price, " \
            "close_confirmed_at, last_event_id, changed_at, " \
            "round(EXTRACT(EPOCH FROM $4::timestamptz - last_seen_at)::numeric, 3) AS last_seen_age_seconds " \
            "FROM #{S}.lead_position_states WHERE ($1::text IS NULL OR unique_code = $1) AND ($2::text IS NULL OR status = $2) " \
            "ORDER BY unique_code, first_seen_at, sub_position_id::numeric LIMIT $3", [unique_code, status, limit, now.utc.iso8601(6)]
          ).to_a
        end
      end

      # How late the lab learned of openings, overall (unique_code nil) and per trader. Only
      # openings with OKX's open time can be measured (`unmeasured` lack it). An open time in the
      # future of the lab's clock is a clock anomaly: counted apart and kept out of the statistics.
      def lag
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, count(*) FILTER (WHERE l >= 0) AS measured, count(*) FILTER (WHERE l IS NULL) AS unmeasured, " \
            "count(*) FILTER (WHERE l < 0) AS clock_anomalies, " \
            "round((min(l) FILTER (WHERE l >= 0))::numeric, 3) AS min_seconds, " \
            "round((percentile_cont(0.5) WITHIN GROUP (ORDER BY l) FILTER (WHERE l >= 0))::numeric, 3) AS median_seconds, " \
            "round((percentile_cont(0.9) WITHIN GROUP (ORDER BY l) FILTER (WHERE l >= 0))::numeric, 3) AS p90_seconds, " \
            "round((max(l) FILTER (WHERE l >= 0))::numeric, 3) AS max_seconds " \
            "FROM (SELECT unique_code, EXTRACT(EPOCH FROM observed_at - exchange_opened_at) AS l " \
            "FROM #{S}.lead_position_events WHERE kind = 'opened') o GROUP BY ROLLUP (unique_code) ORDER BY unique_code NULLS FIRST", []
          ).to_a
        end
      end

      # Per trader: the latest attempt and its outcome, the last complete read and how old it is
      # at `now`, so a stale or failing trader is told from a quiet one.
      def status(now: Time.now.utc)
        @store.with do |db|
          db.exec_params(
            "SELECT unique_code, last_attempt_at, last_outcome, last_complete_read_at, open_positions, last_error, " \
            "round(EXTRACT(EPOCH FROM $1::timestamptz - last_complete_read_at)::numeric, 3) AS complete_read_age_seconds " \
            "FROM #{S}.lead_watch_status ORDER BY unique_code", [now.utc.iso8601(6)]
          ).to_a
        end
      end

      # A trade is a position the lab saw open live (an `opened` event, not a baseline) whose close
      # OKX confirmed. Its stake and prices are the last confirmed state; the entry quote is the one
      # taken at the opening and the exit quote the one taken at its latest disappearance.
      def self.trades_sql(single: false)
        TRADES_SQL.sub("WHERE s.unique_code = $1 AND s.status = 'closed'", "WHERE s.unique_code = $1 AND s.status = 'closed'#{single ? ' AND s.sub_position_id = $2' : ''}")
      end

      TRADES_SQL = <<~SQL
        SELECT s.sub_position_id, s.instrument, s.side, s.leverage, s.margin, s.size, s.open_price, s.close_price,
               s.exchange_opened_at, s.exchange_closed_at, o.observed_at AS entry_observed_at, d.observed_at AS exit_observed_at,
               EXISTS (SELECT 1 FROM #{S}.lead_position_events u WHERE u.unique_code = s.unique_code
                       AND u.sub_position_id = s.sub_position_id AND u.kind = 'updated') AS resized,
               eq.status AS entry_status, eq.bid AS entry_bid, eq.ask AS entry_ask, eq.last AS entry_last,
               xq.status AS exit_status, xq.bid AS exit_bid, xq.ask AS exit_ask, xq.last AS exit_last
        FROM #{S}.lead_position_states s
        JOIN #{S}.lead_position_events o ON o.unique_code = s.unique_code AND o.sub_position_id = s.sub_position_id AND o.kind = 'opened'
        LEFT JOIN #{S}.lead_event_quotes eq ON eq.event_id = o.id
        LEFT JOIN LATERAL (SELECT id, observed_at FROM #{S}.lead_position_events g WHERE g.unique_code = s.unique_code
                           AND g.sub_position_id = s.sub_position_id AND g.kind IN ('disappeared', 'closed') ORDER BY (g.kind = 'disappeared') DESC, id DESC LIMIT 1) d ON true
        LEFT JOIN #{S}.lead_event_quotes xq ON xq.event_id = d.id
        WHERE s.unique_code = $1 AND s.status = 'closed'
        ORDER BY s.exchange_closed_at, s.sub_position_id::numeric
      SQL

      # Every position the lab saw open live, of every trader and in any state, as LeadCopyResult reads it.
      COPIES_SQL = TRADES_SQL.sub("SELECT s.sub_position_id,", "SELECT s.unique_code, s.status, s.mark_price, s.last_seen_at, o.leverage AS opening_leverage, eq.fetched_at AS opening_quote_at, xq.fetched_at AS closing_quote_at, s.sub_position_id,")
                             .sub(/WHERE s\.unique_code = \$1 AND s\.status = 'closed'\nORDER BY .*\n\z/, "ORDER BY o.id\n").freeze

      def copies
        @store.with { |db| db.exec(COPIES_SQL).map { |row| trade(row).merge(row.slice("unique_code", "status", "mark_price", "last_seen_at")) } }
      end

      private

      def filtered_trades_sql(unique_code, instrument, side, cut)
        params = [unique_code]
        # A trade OKX never showed the instrument or side of cannot be named on a page.
        where = ["s.instrument IS NOT NULL", "s.side IS NOT NULL"]
        if instrument
          params << instrument
          where << (instrument.include?("-") ? "s.instrument = $#{params.size}" : "split_part(s.instrument, '-', 1) = $#{params.size}")
        end
        if side
          params << side
          where << "s.side = $#{params.size}"
        end
        if cut
          params << cut.utc.iso8601(6)
          where << "s.exchange_closed_at >= $#{params.size}"
        end
        clause = "WHERE s.unique_code = $1 AND s.status = 'closed'"
        [TRADES_SQL.sub(clause, ([clause] + where).join(" AND ")), params]
      end

      def trade_cursor(row)
        closed = Time.parse(row.fetch("exchange_closed_at").to_s)
        [closed.to_i * 1_000_000 + closed.usec, Integer(row.fetch("sub_position_id"), 10)]
      end

      def format_cursor(cursor) = cursor.join("-")

      def page_trade(row)
        leverage = row["leverage"]
        leader = row["leader_return"]
        { "sub_position_id" => row.fetch("sub_position_id"), "instrument" => row["instrument"], "side" => row["side"],
          "stake" => { "leverage" => decimal_text(leverage), "margin" => decimal_text(row["margin"]), "size" => decimal_text(row["size"]),
                       "open_price" => decimal_text(row["open_price"]) },
          "close_price" => decimal_text(row["close_price"]),
          "exchange_opened_at" => row["exchange_opened_at"] && Time.parse(row["exchange_opened_at"].to_s).utc.iso8601(3),
          "exchange_closed_at" => Time.parse(row.fetch("exchange_closed_at").to_s).utc.iso8601(3),
          "held_seconds" => held_seconds(row["exchange_opened_at"], row.fetch("exchange_closed_at")),
          "trader_return" => leader, "trader_return_levered" => leader && leverage && decimal_text(BigDecimal(leader) * BigDecimal(leverage.to_s), 6),
          "follower_return" => row["follower_return"], "follower_unmeasured_reason" => row["unmeasured_reason"] }
      end

      # Closed trades of `unique_code` (or of one position) as LeadTraderScore reads them.
      def trades(db, unique_code, sub_position_id = nil)
        sql = self.class.trades_sql(single: !sub_position_id.nil?)
        db.exec_params(sql, [unique_code, sub_position_id].compact).map { |row| trade(row) }
      end

      # What a close notification says: the trader's result, what a follower would have had, and
      # the trader's record including this close. Built in the transaction that confirms the close.
      def close_payload(db, unique_code, values, observed_at)
        one = LeadTraderScore.score(trades(db, unique_code, values.fetch("sub_position_id")), min_trades: 1)["recent_trades"].first || {}
        record = LeadTraderScore.summary(LeadTraderScore.score(trades(db, unique_code)))
        opened = values["exchange_opened_at"]
        closed = values.fetch("exchange_closed_at")
        leverage = values["leverage"]
        leader = LeadTraderScore.outcome(values.slice("side", "open_price", "close_price"), BigDecimal("0"))["leader_return"]
        {
          "schema_version" => "trading-lab.lead-close.v1", "venue" => "OKX", "trader_code" => unique_code,
          "instrument" => values["instrument"], "side" => values["side"],
          "stake" => { "leverage" => decimal_text(leverage), "margin" => decimal_text(values["margin"]), "size" => decimal_text(values["size"]),
                       "open_price" => decimal_text(values["open_price"]) },
          "close_price" => decimal_text(values["close_price"]), "exchange_opened_at" => opened && Time.parse(opened.to_s).utc.iso8601(3),
          "exchange_closed_at" => Time.parse(closed.to_s).utc.iso8601(3), "observed_at" => observed_at.utc.iso8601(6),
          "held_seconds" => held_seconds(opened, closed),
          "trader_return" => leader, "trader_return_levered" => leader && leverage && decimal_text(BigDecimal(leader) * BigDecimal(leverage.to_s), 6),
          "follower_return" => one["follower_return"], "follower_unmeasured_reason" => one["unmeasured_reason"] || (one.empty? ? "not_seen_opening" : nil), "trader_record" => record
        }
      end

      # How long the position was open by OKX's own times; unknown if either is missing or they disagree.
      def held_seconds(opened, closed)
        return nil if opened.nil?
        seconds = Time.parse(closed.to_s) - Time.parse(opened.to_s)
        seconds.negative? ? nil : format("%.0f", seconds)
      end

      def decimal_text(value, digits = nil)
        return nil if value.nil?
        number = BigDecimal(value.to_s)
        (digits ? number.round(digits) : number).to_s("F")
      end

      def trade(row)
        quote = lambda do |prefix|
          next nil unless row["#{prefix}_status"]
          { "status" => row["#{prefix}_status"], "bid" => row["#{prefix}_bid"], "ask" => row["#{prefix}_ask"], "last" => row["#{prefix}_last"] }
        end
        row.reject { |key, _| key.start_with?("entry_", "exit_") && !key.end_with?("_observed_at") }
           .merge("resized" => row["resized"] == "t", "entry_quote" => quote.call("entry"), "exit_quote" => quote.call("exit"))
      end

      def position_row(position)
        {
          "sub_position_id" => position.fetch("sub_position_id"), "hidden" => position.fetch("hidden"),
          "exchange_opened_at" => position["opened_at"], "instrument" => position["instrument"], "side" => position["side"],
          "leverage" => position["leverage"], "open_price" => position["open_price"], "size" => position["size"],
          "margin" => position["margin"], "mark_price" => position["mark_price"], "unrealized_pnl" => position["unrealized_pnl"],
          "previous_size" => position["previous_size"]
        }
      end

      # The position as this read lists it. A detail the read hides keeps its last visible value;
      # the mark and unrealized PnL are always this read's, so they are NULL when it hides them.
      def refresh(db, unique_code, position, at, event_id)
        hidden = position.fetch("hidden")
        db.exec_params(
          "INSERT INTO #{S}.lead_position_states (unique_code, sub_position_id, status, hidden, instrument, side, leverage, open_price, size, " \
          "margin, mark_price, unrealized_pnl, exchange_opened_at, first_seen_at, last_seen_at, details_seen_at, last_event_id, changed_at) " \
          "VALUES ($1, $2, 'open', $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $13, $14, $15, $13) " \
          "ON CONFLICT (unique_code, sub_position_id) DO UPDATE SET status = 'open', hidden = EXCLUDED.hidden, " \
          "#{STATE_DETAILS.map { |name| "#{name} = COALESCE(EXCLUDED.#{name}, #{S}.lead_position_states.#{name})" }.join(', ')}, " \
          "mark_price = EXCLUDED.mark_price, unrealized_pnl = EXCLUDED.unrealized_pnl, last_seen_at = EXCLUDED.last_seen_at, " \
          "details_seen_at = COALESCE(EXCLUDED.details_seen_at, #{S}.lead_position_states.details_seen_at), disappeared_at = NULL, " \
          "exchange_closed_at = NULL, close_price = NULL, close_confirmed_at = NULL, " \
          "changed_at = CASE WHEN #{S}.lead_position_states.last_event_id = EXCLUDED.last_event_id THEN #{S}.lead_position_states.changed_at " \
          "ELSE EXCLUDED.changed_at END, last_event_id = EXCLUDED.last_event_id",
          [unique_code, position.fetch("sub_position_id"), hidden ? "t" : "f", position["instrument"], position["side"], position["leverage"],
           position["open_price"], position["size"], position["margin"], position["mark_price"], position["unrealized_pnl"], position["opened_at"],
           at, hidden ? nil : at, event_id]
        )
      end

      # Gone from consecutive complete reads: the state keeps what was last confirmed and waits for
      # the closed history.
      def mark_gone(db, unique_code, sub_position_id, at, event_id)
        db.exec_params(
          "UPDATE #{S}.lead_position_states SET status = 'close_pending', disappeared_at = $3, last_event_id = $4, changed_at = $3 " \
          "WHERE unique_code = $1 AND sub_position_id = $2", [unique_code, sub_position_id, at, event_id]
        )
      end

      # A disappearance repeats what the position looked like when it was last known open.
      def gone_row(last)
        row = { "sub_position_id" => last.fetch("sub_position_id"), "mark_price" => nil, "unrealized_pnl" => nil }
        DETAILS.each { |name| row[name] = last[name] }
        row["hidden"] = last.fetch("hidden") == "t"
        row
      end

      # A sequence alone lets a later commit advance a reader past an uncommitted ID.
      # Acquire before any trader lock, including on multi-trader Prism pages. The two-key
      # namespace is separate from the one-key trader and OKX throttle locks.
      def publication_transaction(db)
        db.transaction do
          db.exec("SELECT pg_advisory_xact_lock(hashtext('trading_lab'), hashtext('lead_position_events'))")
          yield
        end
      end

      def insert(db, values)
        Integer(db.exec_params(
          "INSERT INTO #{S}.lead_position_events (#{COLUMNS.join(', ')}) VALUES (#{COLUMNS.each_index.map { |index| "$#{index + 1}" }.join(', ')}) RETURNING id",
          COLUMNS.map { |column| column == "hidden" ? (values.fetch(column) ? "t" : "f") : values[column] }
        ).first.fetch("id"), 10)
      end

      def touch(db, unique_code, at, outcome, complete_read_at: nil, open_positions: nil, error: nil)
        db.exec_params(
          "INSERT INTO #{S}.lead_watch_status (unique_code, last_attempt_at, last_outcome, last_complete_read_at, open_positions, last_error) " \
          "VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (unique_code) DO UPDATE SET last_attempt_at = EXCLUDED.last_attempt_at, " \
          "last_outcome = EXCLUDED.last_outcome, last_error = EXCLUDED.last_error, " \
          "last_complete_read_at = COALESCE(EXCLUDED.last_complete_read_at, #{S}.lead_watch_status.last_complete_read_at), " \
          "open_positions = COALESCE(EXCLUDED.open_positions, #{S}.lead_watch_status.open_positions)",
          [unique_code, at, outcome, complete_read_at, open_positions, error]
        )
      end
    end
  end
end
