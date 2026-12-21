# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "time"
require_relative "research_store"
require_relative "traders"
require_relative "okx_lead_traders"
require_relative "follow_plan"

module ZeroXDA
  module TradingLab
    # Subscriptions to lead traders and the outbox of openings their subscribers should hear
    # about. The lab decides *whether* an opening is worth telling (the freshness policy below)
    # and keeps what was told; a consumer such as the Telegram bot decides *how* and to whom,
    # and never learns more than an opaque owner reference.
    #
    # Only a fresh, readable opening is ever queued: it must name its instrument and side, carry
    # OKX's open time, have been seen soon after that time and soon after the trader's previous
    # complete read. A position discovered after an outage or long after it opened is recorded
    # as an event but never announced as new.
    class LeadWatchNotifications
      S = ResearchStore::SCHEMA
      OWNER = /\A[0-9a-f]{64}\z/
      # How late (seconds) the lab may see an opening after OKX's open time and still announce it.
      MAX_LAG_SECONDS = 600
      # How long the trader may have gone unread before the read that found the opening.
      MAX_GAP_SECONDS = 600
      # A queued notification older than this is no longer handed out: telling someone about an
      # opening a quarter of an hour late would be the stale alert the policy exists to prevent.
      DELIVERY_WINDOW_SECONDS = 900
      MAX_SUBSCRIPTIONS_PER_OWNER = 20
      RECOMMENDATION_HIDE_SECONDS = 7 * 24 * 60 * 60
      # Active hides one owner may hold; expired hides are deleted on that owner's next hide.
      MAX_RECOMMENDATION_HIDES_PER_OWNER = 200
      # A position stops being watched once it is closed, and also when the exchange never confirmed
      # the close (`close_unconfirmed` is final), so neither keeps a trader on the watcher's list.
      WATCHED_POSITION = "p.status NOT IN ('closed', 'close_unconfirmed')"
      # Every trader the watcher must follow: subscribed to, or holding a position someone still watches.
      TRACKED_TRADERS = "SELECT unique_code FROM #{S}.lead_watch_subscriptions UNION " \
                        "SELECT w.unique_code FROM #{S}.position_watches w " \
                        "JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id) WHERE #{WATCHED_POSITION}".freeze
      MAX_SUBSCRIBED_TRADERS = 50
      FOCUS_RETRY_SECONDS = 60
      MAX_BATCH = 100
      LABEL = /\A[[:print:]]{1,64}\z/
      OUTCOMES = %w[sent undeliverable].freeze

      # Whether an `opened` event may be announced. Pure, so the policy is tested on its own.
      # Returns [eligible, reason].
      def self.eligible(event, observed_at:, previous_read_at:)
        return [false, "not_an_opening"] unless event["kind"] == "opened"
        return [false, "hidden"] if event["hidden"] == true || event["hidden"] == "t"
        return [false, "no_side"] if event["side"].nil?
        return [false, "no_instrument"] if event["instrument"].nil?
        opened = event["exchange_opened_at"]
        return [false, "no_open_time"] if opened.nil?
        lag = observed_at - Time.parse(opened.to_s)
        return [false, "clock_anomaly"] if lag.negative?
        return [false, "late"] if lag > MAX_LAG_SECONDS
        return [false, "first_read"] if previous_read_at.nil?
        return [false, "blind_gap"] if observed_at - Time.parse(previous_read_at.to_s) > MAX_GAP_SECONDS
        [true, "fresh"]
      end

      KINDS = %w[opened closed loss_streak suggestion].freeze
      # What the Prism feed carries (schema 2), and what the plain feed carries.
      PRISM_KINDS = %w[opened closed loss_streak].freeze
      PLAIN_KINDS = %w[loss_streak suggestion].freeze
      # A close is news only while it is recent: OKX's closed history may lag, but not for long.
      MAX_CLOSE_LAG_SECONDS = 1800
      # How long a v2 opening waits for the quote the watcher keeps right after it before it is
      # handed out without one.
      QUOTE_GRACE_SECONDS = 20

      # Whether a confirmed close may be announced. Pure. `event` is the `closed` event as stored.
      def self.closing_eligible(event, observed_at:)
        return [false, "not_a_close"] unless event["kind"] == "closed"
        return [false, "hidden"] if event["hidden"] == true || event["hidden"] == "t"
        return [false, "no_side"] if event["side"].nil?
        return [false, "no_instrument"] if event["instrument"].nil?
        closed = event["exchange_closed_at"]
        return [false, "no_close_time"] if closed.nil?
        lag = observed_at - Time.parse(closed.to_s)
        return [false, "clock_anomaly"] if lag < -60
        return [false, "late"] if lag > MAX_CLOSE_LAG_SECONDS
        [true, "fresh"]
      end

      # Queues `event` (just inserted with `event_id`) for every current subscriber of its
      # trader, inside the caller's transaction. Returns the number of notifications queued.
      def self.enqueue(db, event, event_id:, observed_at:, previous_read_at:)
        eligible, = eligible(event, observed_at: observed_at, previous_read_at: previous_read_at)
        return 0 unless eligible
        queue(db, kind: "opened", unique_code: event.fetch("unique_code"), dedupe_key: "opened:#{event_id}",
                  at: observed_at, event_id: event_id, to: :subscribers)
      end

      # Queues one notification of `kind` about `unique_code` for each owner in `to` (an Array of
      # owner references) or, with `to: :subscribers`, for current trader subscribers; a close goes only to owners told of that
      # position's opening and to watchers of that position.
      # The same `dedupe_key` is queued at most once per owner. Runs in the caller's transaction.
      def self.queue(db, kind:, unique_code:, dedupe_key:, at:, to:, payload: {}, event_id: nil)
        raise ArgumentError, "kind must be one of #{KINDS.join(', ')}" unless KINDS.include?(kind)
        raise ArgumentError, "payload must be an object" unless payload.is_a?(Hash)
        values = [kind, unique_code, event_id, dedupe_key, JSON.generate(payload), at.utc.iso8601(6)]
        insert = "INSERT INTO #{S}.lead_watch_notifications (kind, unique_code, event_id, dedupe_key, payload, created_at, owner_ref) "
        if to == :subscribers && kind == "closed"
          # A close is news only to whoever followed the trade from its start: an owner subscribed to the
          # trader before OKX opened the position, was queued its opening (not refused as undeliverable),
          # or watches the position. A subscriber who joined mid-trade, or never heard of the opening,
          # would get a close out of nowhere.
          recipients = <<~SQL
            SELECT o.owner_ref FROM #{S}.lead_watch_notifications o
            JOIN #{S}.lead_position_events oe ON oe.id = o.event_id
            JOIN #{S}.lead_position_events ce ON ce.id = $3 AND ce.unique_code = oe.unique_code AND ce.sub_position_id = oe.sub_position_id
            JOIN #{S}.lead_watch_subscriptions s ON s.owner_ref = o.owner_ref AND s.unique_code = o.unique_code
            WHERE o.kind = 'opened' AND o.unique_code = $2
              AND s.created_at <= COALESCE(oe.exchange_opened_at, oe.observed_at)
              AND NOT EXISTS (SELECT 1 FROM #{S}.lead_watch_deliveries d WHERE d.notification_id = o.id AND d.outcome = 'undeliverable')
            UNION SELECT w.owner_ref FROM #{S}.position_watches w
            JOIN #{S}.lead_position_events e USING (unique_code, sub_position_id)
            WHERE e.id = $3 AND e.unique_code = $2
          SQL
          db.exec_params("#{insert}SELECT $1, $2, $3, $4, $5::jsonb, $6, owner_ref FROM (#{recipients}) recipients ON CONFLICT DO NOTHING",
                         values).cmd_tuples
        elsif to == :subscribers
          recipients = "SELECT owner_ref FROM #{S}.lead_watch_subscriptions WHERE unique_code = $2"
          db.exec_params("#{insert}SELECT $1, $2, $3, $4, $5::jsonb, $6, owner_ref FROM (#{recipients}) recipients ON CONFLICT DO NOTHING",
                         values).cmd_tuples
        else
          owners = Array(to).map(&:to_s)
          raise ArgumentError, "owner reference is invalid" unless owners.all? { |owner| OWNER.match?(owner) }
          return 0 if owners.empty?
          db.exec_params("#{insert}SELECT $1, $2, $3, $4, $5::jsonb, $6, unnest($7::text[]) ON CONFLICT DO NOTHING",
                         values + ["{#{owners.join(',')}}"]).cmd_tuples
        end
      end

      def initialize(store, okx: OkxLeadTraders.new, clock: -> { Time.now.utc }, quotes: nil)
        @store = store
        @okx = okx
        @clock = clock
        @quotes = quotes
      end

      # The owner's subscriptions with what the watcher currently knows about each trader.
      def subscriptions(owner)
        owner = owner!(owner)
        @store.with do |db|
          rows = db.exec_params(
            "SELECT s.unique_code, s.label, s.created_at, w.last_outcome, w.last_complete_read_at, w.open_positions, " \
            "CASE WHEN t.baselined_at IS NULL OR w.last_complete_read_at IS NULL THEN 0 ELSE " \
            "LEAST(90, GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (LEAST(w.last_complete_read_at, $2::timestamptz) - " \
            "GREATEST(s.created_at, t.baselined_at))) / 86400))) END::integer AS replay_days, " \
            "round(EXTRACT(EPOCH FROM $2::timestamptz - w.last_complete_read_at)::numeric, 3) AS complete_read_age_seconds " \
            "FROM #{S}.lead_watch_subscriptions s LEFT JOIN #{S}.lead_watch_status w ON w.unique_code = s.unique_code " \
            "LEFT JOIN #{S}.lead_watch_targets t ON t.unique_code = s.unique_code " \
            "WHERE s.owner_ref = $1 ORDER BY s.created_at, s.unique_code", [owner, @clock.call.iso8601(6)]
          ).to_a
          traders = Traders.dto(db, venue: "okx", codes: rows.map { |row| row.fetch("unique_code") })
          rows.map { |row| row.merge("trader" => traders.fetch(row.fetch("unique_code"))) }
        end
      end

      def recommendation_hides(owner)
        owner = owner!(owner)
        @store.with do |db|
          db.exec_params(<<~SQL, [owner, @clock.call.iso8601(6)]).map do |row|
            SELECT unique_code, label, hidden_until FROM #{S}.recommendation_hides
            WHERE owner_ref = $1 AND hidden_until > $2::timestamptz ORDER BY unique_code
          SQL
            row.merge("hidden_until" => Time.parse(row.fetch("hidden_until")).utc.iso8601(3))
          end
        end
      end

      # Retries during the active seven-day window do not extend the expiry.
      def hide_recommendation(owner, code, label: nil)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(code.to_s)

        label = label.to_s.strip
        label = nil if label.empty?
        raise ArgumentError, "label must be 1 to 64 printable characters" if label && !LABEL.match?(label)

        now = @clock.call
        @store.with do |db|
          db.transaction do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext($1))", ["lead_watch:recommendation_hides:#{owner}"])
            # Once the owner's expired hides are gone, a remaining row is an active hide whose expiry stays.
            db.exec_params("DELETE FROM #{S}.recommendation_hides WHERE owner_ref = $1 AND hidden_until <= $2::timestamptz",
                           [owner, now.iso8601(6)])
            active = db.exec_params("SELECT 1 FROM #{S}.recommendation_hides WHERE owner_ref = $1 AND unique_code = $2",
                                    [owner, code]).ntuples.positive?
            unless active
              mine = Integer(db.exec_params("SELECT count(*) FROM #{S}.recommendation_hides WHERE owner_ref = $1", [owner]).first["count"], 10)
              raise Limit, "recommendation_hide_limit" if mine >= MAX_RECOMMENDATION_HIDES_PER_OWNER

              db.exec_params("INSERT INTO #{S}.recommendation_hides (owner_ref, unique_code, hidden_until, label) VALUES ($1, $2, $3::timestamptz, $4)",
                             [owner, code, (now + RECOMMENDATION_HIDE_SECONDS).iso8601(6), label])
            end
          end
        end
        { "unique_code" => code, "hidden" => true }
      end

      def restore_recommendation(owner, code)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(code.to_s)

        @store.with do |db|
          db.exec_params("DELETE FROM #{S}.recommendation_hides WHERE owner_ref = $1 AND unique_code = $2", [owner, code])
        end
        { "unique_code" => code, "hidden" => false }
      end

      # Subscribes `owner` to `unique_code`. The trader is read once from OKX first, so a trader
      # whose positions OKX does not serve is refused instead of being watched in vain. Returns
      # the subscription and how many of the trader's open positions OKX hides.
      def subscribe(owner, unique_code, label)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        label = label.to_s.strip
        raise ArgumentError, "label must be 1 to 64 printable characters" unless LABEL.match?(label)
        read = observable { @okx.current_positions(unique_code) }
        hidden = read.fetch("positions").count { |position| position["hidden"] }
        at = @clock.call.iso8601(6)
        @store.with do |db|
          db.transaction do
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext('lead_watch:subscriptions'))", [])
            existing = db.exec_params("SELECT 1 FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1 AND unique_code = $2", [owner, unique_code]).ntuples.positive?
            unless existing
              mine = Integer(db.exec_params("SELECT count(*) FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1", [owner]).first["count"], 10)
              raise Limit, "subscription_limit" if mine >= MAX_SUBSCRIPTIONS_PER_OWNER
              known = db.exec_params("SELECT 1 FROM (#{TRACKED_TRADERS}) t WHERE unique_code = $1 LIMIT 1", [unique_code]).ntuples.positive?
              traders = Integer(db.exec("SELECT count(*) FROM (#{TRACKED_TRADERS}) t").first["count"], 10)
              raise Limit, "watch_capacity" if !known && traders >= MAX_SUBSCRIBED_TRADERS
            end
            db.exec_params(
              "INSERT INTO #{S}.lead_watch_subscriptions (owner_ref, unique_code, label, created_at) VALUES ($1, $2, $3, $4) " \
              "ON CONFLICT (owner_ref, unique_code) DO UPDATE SET label = EXCLUDED.label", [owner, unique_code, label, at]
            )
          end
        end
        { "unique_code" => unique_code, "label" => label, "open_positions" => read.fetch("positions").size,
          "hidden_positions" => hidden, "complete" => read.fetch("complete") }
      end

      # Removes the subscription; its undelivered notifications are no longer handed out.
      def unsubscribe(owner, unique_code)
        owner = owner!(owner)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        @store.with do |db|
          db.exec_params("DELETE FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1 AND unique_code = $2", [owner, unique_code]).cmd_tuples.positive?
        end
      end

      def focused_traders
        @store.with do |db|
          db.exec(<<~SQL).map { |row| row.fetch("unique_code") }
            SELECT DISTINCT w.unique_code FROM #{S}.position_watches w
            JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
            WHERE #{WATCHED_POSITION} ORDER BY w.unique_code
          SQL
        end
      end

      # One least-recently sampled contract per turn, shared by every interested owner.
      def refresh_focus_market(context)
        # A contract that just failed waits its turn, so one unreadable contract never starves the others.
        now = @clock.call
        @focus_failed = (@focus_failed || {}).select { |_, at| now - at < FOCUS_RETRY_SECONDS }
        instrument = @store.with do |db|
          db.exec_params(<<~SQL, ["{#{@focus_failed.keys.join(',')}}"]).first&.fetch("instrument")
            SELECT p.instrument FROM #{S}.position_watches w
            JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
            LEFT JOIN #{S}.position_focus_markets m ON m.instrument=p.instrument
            WHERE p.status='open' AND NOT p.hidden AND p.instrument ~ '^[A-Z0-9]{1,20}-[A-Z0-9]{2,10}(-SWAP)?$'
              AND p.instrument <> ALL($1::text[])
              AND (m.fetched_at IS NULL OR m.fetched_at < now() - interval '1 minute')
            GROUP BY p.instrument, m.fetched_at ORDER BY m.fetched_at NULLS FIRST, p.instrument LIMIT 1
          SQL
        end
        return unless instrument
        market = begin
          context.context(instrument)
        rescue StandardError
          @focus_failed[instrument] = now
          raise
        end
        @store.with do |db|
          db.exec_params(<<~SQL, [instrument, market.fetch("fetched_at"), JSON.generate(market)])
            INSERT INTO #{S}.position_focus_markets (instrument, fetched_at, market) VALUES ($1,$2,$3)
            ON CONFLICT (instrument) DO UPDATE SET fetched_at=EXCLUDED.fetched_at, market=EXCLUDED.market
            WHERE #{S}.position_focus_markets.fetched_at < EXCLUDED.fetched_at
          SQL
        end
      end

      def focus_market(instrument)
        @store.with do |db|
          row = db.exec_params("SELECT market FROM #{S}.position_focus_markets WHERE instrument=$1 AND fetched_at >= now() - interval '2 minutes'", [instrument]).first
          JSON.parse(row.fetch("market")) if row
        end
      end

      def focus_opening(owner, id)
        row = @store.with do |db|
          db.exec_params(<<~SQL, [owner!(owner), id]).first
            SELECT n.unique_code, e.sub_position_id, e.instrument, p.side, p.leverage, p.open_price, p.mark_price
            FROM #{S}.lead_watch_notifications n
            JOIN #{S}.lead_position_events e ON e.id=n.event_id
            JOIN #{S}.lead_position_states p ON p.unique_code=n.unique_code AND p.sub_position_id=e.sub_position_id
            WHERE n.id=$2 AND n.owner_ref=$1 AND n.kind='opened'
          SQL
        end
        return unless row
        # A position the owner already follows stays theirs after it closes, so its frozen plan is still
        # answered; only a new follow needs an open position.
        return row if following?(owner, row["unique_code"], row["sub_position_id"])
        return unless position_watch(owner, row["unique_code"], row["sub_position_id"], remove: false)

        row
      end

      def following?(owner, code, position)
        @store.with do |db|
          db.exec_params("SELECT 1 FROM #{S}.position_watches WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3",
                         [owner!(owner), code, position]).ntuples.positive?
        end
      end

      def budget(owner)
        @store.with do |db|
          db.exec_params("SELECT budget FROM #{S}.follow_budgets WHERE owner_ref=$1", [owner!(owner)]).first&.fetch("budget")
        end
      end

      # Project only explicitly accepted plans; old plan_margin-only previews are not consent.
      def budget_view(owner)
        row = @store.with do |db|
          db.exec_params(<<~SQL, [owner!(owner)]).first
            SELECT (SELECT budget FROM #{S}.follow_budgets WHERE owner_ref=$1) AS budget,
                   COALESCE(jsonb_agg(jsonb_build_object(
                     'instrument', p.instrument, 'side', p.side, 'margin', w.plan->>'margin',
                     'planned_loss', w.plan->>'planned_loss', 'status', p.status
                   ) ORDER BY w.created_at, w.unique_code, w.sub_position_id), '[]'::jsonb) AS active_positions
            FROM #{S}.position_watches w JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
            WHERE w.owner_ref=$1 AND w.plan IS NOT NULL AND p.status <> 'closed'
          SQL
        end
        positions = JSON.parse(row.fetch("active_positions"))
        unknown = positions.any? { |position| position["status"] == "close_unconfirmed" }
        { "budget" => row["budget"], "active_positions" => unknown ? nil : positions.map { |position| position.except("status") } }
      end

      # Whole units or cents, from one USDT up: a budget is a sum a person can lose, not a rounding.
      def set_budget(owner, amount)
        raise ArgumentError, "budget must be a number of USDT from 10 to 1000000" unless amount.is_a?(String) && /\A\d{1,7}(?:\.\d{1,2})?\z/.match?(amount) &&
                                                                                          (10..1_000_000).cover?(BigDecimal(amount))
        owner = owner!(owner)
        @store.with do |db|
          db.transaction do
            lock_owner(db, owner)
            db.exec_params(<<~SQL, [owner, amount, @clock.call.iso8601(6)]).first.fetch("budget")
              INSERT INTO #{S}.follow_budgets (owner_ref, budget, updated_at) VALUES ($1,$2,$3)
              ON CONFLICT (owner_ref) DO UPDATE SET budget=EXCLUDED.budget, updated_at=EXCLUDED.updated_at RETURNING budget
            SQL
          end
        end
      end

      # Focus returns a preview. Only an explicit accept freezes an actionable plan and reserves margin.
      def follow_plan(owner, opening, market, accept: false)
        owner = owner!(owner)
        @store.with do |db|
          db.transaction do
            # Serialize exposure across different positions for this owner, including budget changes.
            lock_owner(db, owner)
            keys = [owner, opening.fetch("unique_code"), opening.fetch("sub_position_id")]
            next if accept && acceptance_cancelled?(db, keys)

            current = db.exec_params(<<~SQL, keys).first
              SELECT w.plan, p.status, p.hidden, p.side, p.leverage, p.open_price, p.mark_price, p.last_seen_at
              FROM #{S}.position_watches w JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
              WHERE w.owner_ref=$1 AND w.unique_code=$2 AND w.sub_position_id=$3
              FOR UPDATE OF w FOR SHARE OF p
            SQL
            next unless current
            next JSON.parse(current["plan"]) if current["plan"]
            next if accept && !accepting_open_position?(current)

            price = market&.dig("change_24h", "last") || current["mark_price"]
            budget = db.exec_params("SELECT budget FROM #{S}.follow_budgets WHERE owner_ref=$1", [owner]).first&.fetch("budget")
            instrument = opening.fetch("instrument")
            record = trader_record(db, opening.fetch("unique_code"))
            plan = FollowPlan.build(position: current, instrument: instrument, price: price, budget: budget,
                                    exposure: reserved_exposure(db, keys), record: record)
            if accept && %w[go reduced].include?(plan["verdict"])
              db.exec_params("UPDATE #{S}.position_watches SET plan_margin=$4, plan=$5 WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3",
                             keys + [plan.fetch("margin"), JSON.generate(plan)])
            end
            plan
          end
        end
      end

      # Cancels the paper acceptance only. This never calls an exchange or unsubscribes a trader.
      def cancel_acceptance(owner, id)
        owner = owner!(owner)
        @store.with do |db|
          db.transaction do
            lock_owner(db, owner)
            position = db.exec_params(<<~SQL, [owner, id]).first
              SELECT n.unique_code, e.sub_position_id, p.status
              FROM #{S}.lead_watch_notifications n
              JOIN #{S}.lead_position_events e ON e.id=n.event_id
              JOIN #{S}.lead_position_states p ON p.unique_code=n.unique_code AND p.sub_position_id=e.sub_position_id
              WHERE n.owner_ref=$1 AND n.id=$2 AND n.kind='opened'
              FOR SHARE OF p
            SQL
            next unless position

            if position["status"] != "closed"
              keys = [owner, position.fetch("unique_code"), position.fetch("sub_position_id")]
              db.exec_params(<<~SQL, keys)
                INSERT INTO #{S}.cancelled_paper_acceptances (owner_ref, unique_code, sub_position_id)
                VALUES ($1,$2,$3) ON CONFLICT DO NOTHING
              SQL
              db.exec_params("DELETE FROM #{S}.position_watches WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3", keys)
            end
            { "cancelled" => true }
          end
        end
      end

      # The trader's record on the connection the plan's transaction already holds.
      def trader_record(db, unique_code)
        LeadWatchStore.new(@store).record_summary_in(db, unique_code)
      end
      private :trader_record

      def acceptance_cancelled?(db, keys)
        db.exec_params(<<~SQL, keys).ntuples.positive?
          SELECT 1 FROM #{S}.cancelled_paper_acceptances
          WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3
        SQL
      end

      def accepting_open_position?(position)
        return false unless position["status"] == "open" && position["hidden"] == "f"

        age = @clock.call - Time.parse(position.fetch("last_seen_at"))
        age.between?(0, MAX_LAG_SECONDS)
      end

      def lock_owner(db, owner)
        db.exec_params("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [owner])
      end

      def reserved_exposure(db, keys)
        db.exec_params(<<~SQL, keys).map do |row|
          SELECT p.instrument, p.side, w.plan_margin FROM #{S}.position_watches w
          JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
          WHERE w.owner_ref=$1 AND w.plan IS NOT NULL AND p.status <> 'closed'
            AND NOT (w.unique_code=$2 AND w.sub_position_id=$3)
        SQL
          { instrument: row["instrument"], side: row["side"], margin: row["plan_margin"] }
        end
      end

      # How a delivered opening stands now, for the card a person keeps: the trader's position (open, its
      # close being confirmed, closed with its price) and the latest market reading. Read only: it follows
      # nothing and plans nothing. Nil unless the opening was delivered to this owner.
      # Only the owner's actual opening notifications are actionable. Never reconstruct
      # a personal entry from the lead trader's price or from an unaccepted watch.
      def paper_activity(owner)
        rows = @store.with do |db|
          db.exec_params(<<~SQL, [owner!(owner)]).to_a
            WITH activity AS (
              SELECT n.id, n.unique_code, e.sub_position_id, e.instrument, e.observed_at,
                     p.side, p.status, p.exchange_closed_at, w.plan,
                     row_number() OVER (PARTITION BY p.status = 'closed', w.plan IS NOT NULL
                       ORDER BY p.exchange_closed_at DESC NULLS LAST, n.id DESC) AS rank
              FROM #{S}.lead_watch_notifications n
              JOIN #{S}.lead_position_events e ON e.id = n.event_id
              JOIN #{S}.lead_position_states p ON p.unique_code = n.unique_code AND p.sub_position_id = e.sub_position_id
              LEFT JOIN #{S}.position_watches w ON w.owner_ref = n.owner_ref AND w.unique_code = n.unique_code
                AND w.sub_position_id = e.sub_position_id
              WHERE n.owner_ref = $1 AND n.kind = 'opened' AND (p.status <> 'closed' OR w.plan IS NOT NULL)
                AND NOT EXISTS (SELECT 1 FROM #{S}.cancelled_paper_acceptances c WHERE c.owner_ref = n.owner_ref
                  AND c.unique_code = n.unique_code AND c.sub_position_id = e.sub_position_id)
            )
            SELECT a.*, q.status AS quote_status, q.bid, q.ask, d.observed_at AS exit_at
            FROM activity a
            LEFT JOIN LATERAL (
              SELECT id, observed_at FROM #{S}.lead_position_events x WHERE a.status = 'closed'
                AND x.unique_code = a.unique_code AND x.sub_position_id = a.sub_position_id
                AND x.kind IN ('disappeared', 'closed')
              ORDER BY (x.kind = 'disappeared') DESC, id DESC LIMIT 1
            ) d ON true
            LEFT JOIN #{S}.lead_event_quotes q ON q.event_id = d.id
            WHERE a.rank <= 20
            ORDER BY a.exchange_closed_at DESC NULLS FIRST, a.id DESC
          SQL
        end
        { "items" => rows.map { |row| paper_item(row) } }
      end

      def paper_item(row)
        plan = row["plan"] && JSON.parse(row["plan"])
        item = row.slice("unique_code", "instrument", "side", "status").merge(
          "opening_id" => row.fetch("id").to_s, "accepted" => !plan.nil?,
          "observed_at" => Time.parse(row.fetch("observed_at")).utc.iso8601(3)
        )
        return item unless row["status"] == "closed"

        item["closed_at"] = Time.parse(row["exchange_closed_at"]).utc.iso8601(3) if row["exchange_closed_at"]
        item["result"] = paper_result(row, plan)
        item
      end
      private :paper_item

      # A fixed-size estimate at the observed executable side. Costs use the frozen
      # plan assumptions on each leg. No fallback to the trader's close price.
      def paper_result(row, plan)
        return unless plan && row["quote_status"] == "fresh" && row["exit_at"] && %w[long short].include?(plan["side"])
        short = plan["side"] == "short"
        values = [plan["price"], plan["notional"], plan["fee_bps_per_side"], plan["slippage_bps_per_side"], row[short ? "ask" : "bid"]]
        entry, size, fee, slip, exit_price = values.map { |value| BigDecimal(value.to_s, exception: false) }
        return unless [entry, size, exit_price].all? { |v| v&.finite? && v.positive? } &&
                      [fee, slip].all? { |v| v&.finite? && v >= 0 }

        ratio = exit_price / entry
        gross = size * (ratio - 1) * (short ? -1 : 1)
        turnover = size * (1 + ratio)
        fees = turnover * fee / 10_000
        slippage = turnover * slip / 10_000
        { "entry" => entry.to_s("F"), "exit" => exit_price.to_s("F"), "exit_at" => Time.parse(row["exit_at"]).utc.iso8601(3),
          "fees" => fees.round(6).to_s("F"), "slippage" => slippage.round(6).to_s("F"),
          "net_usdt" => (gross - fees - slippage).round(6).to_s("F") }
      end
      private :paper_result

      def opening_status(owner, id)
        row = @store.with do |db|
          db.exec_params(<<~SQL, [owner!(owner), id]).first
            SELECT n.unique_code, e.sub_position_id, e.instrument, p.side, p.leverage, p.open_price, p.mark_price,
                   p.unrealized_pnl, p.status, p.last_seen_at, p.close_price, p.exchange_closed_at, w.plan,
                   w.owner_ref IS NOT NULL AS following
            FROM #{S}.lead_watch_notifications n
            JOIN #{S}.lead_position_events e ON e.id=n.event_id
            JOIN #{S}.lead_position_states p ON p.unique_code=n.unique_code AND p.sub_position_id=e.sub_position_id
            LEFT JOIN #{S}.position_watches w ON w.owner_ref=n.owner_ref AND w.unique_code=n.unique_code AND w.sub_position_id=e.sub_position_id
            WHERE n.id=$2 AND n.owner_ref=$1 AND n.kind='opened'
          SQL
        end
        return unless row

        times = %w[last_seen_at exchange_closed_at].to_h { |key| [key, row[key] && Time.parse(row[key]).utc.iso8601(3)] }
        row.except("plan", "following").merge(times).merge(
          "following" => row["following"] == "t", "plan" => row["plan"] && JSON.parse(row["plan"]), "market" => focus_market(row.fetch("instrument")),
          "quote" => live_quote(row), "timeline" => position_timeline(row.fetch("unique_code"), row.fetch("sub_position_id"))
        )
      end

      TIMELINE_KINDS = %w[opened updated revealed disappeared closed].freeze

      # What happened to the position, oldest first: the opening (with the quote the lab kept right after
      # it, crossed on the side a taker pays), size changes, a reveal, a disappearance and the confirmed close.
      def position_timeline(unique_code, sub_position_id)
        rows = @store.with do |db|
          db.exec_params(<<~SQL, [unique_code, sub_position_id]).to_a
            SELECT e.id, e.kind, e.observed_at, e.exchange_opened_at, e.exchange_closed_at, e.side, e.size, e.previous_size,
                   e.close_price, q.status AS quote_status, q.last AS quote_last, q.bid AS quote_bid, q.ask AS quote_ask
            FROM #{S}.lead_position_events e
            LEFT JOIN #{S}.lead_event_quotes q ON q.event_id = e.id
            WHERE e.unique_code = $1 AND e.sub_position_id = $2 AND e.kind IN (#{TIMELINE_KINDS.map { |kind| "'#{kind}'" }.join(', ')})
            ORDER BY e.id
          SQL
        end
        rows.map { |event| timeline_entry(event) }
      end

      def timeline_entry(event)
        kind = event.fetch("kind")
        at = { "opened" => event["exchange_opened_at"], "closed" => event["exchange_closed_at"] }[kind] || event.fetch("observed_at")
        entry = { "kind" => kind, "at" => Time.parse(at).utc.iso8601(3), "observed_at" => Time.parse(event.fetch("observed_at")).utc.iso8601(3) }
        entry.merge!("size" => decimal_text(event["size"]), "previous_size" => decimal_text(event["previous_size"])) if kind == "updated"
        entry["close_price"] = decimal_text(event["close_price"]) if kind == "closed"
        entry["signal_price"] = signal_price(event) if kind == "opened"
        entry
      end

      # The price a taker acting on the news could have had: ask for a long, bid for a short, last if the
      # book side was empty. Nil when the lab kept no fresh quote.
      def signal_price(event)
        return unless event["quote_status"] == "fresh" && event["quote_last"]

        decimal_text(event["side"] == "short" ? event["quote_bid"] || event["quote_last"] : event["quote_ask"] || event["quote_last"])
      end

      # The contract's public OKX ticker now (OkxQuotes), only while the position is still open.
      def live_quote(row)
        return unless @quotes && row["instrument"] && %w[open close_pending].include?(row["status"])

        @quotes.quote(row.fetch("instrument"))
      end

      # Numbers as the store keeps them, like the rest of the status.
      def decimal_text(value)
        value&.to_s
      end

      def recent_channel_signal(instrument)
        @store.with do |db|
          db.exec_params(<<~SQL, [instrument]).first
            SELECT m.channel, m.published_at, s.side FROM #{S}.telegram_messages m
            JOIN LATERAL (
              SELECT id FROM #{S}.telegram_message_revisions
              WHERE message_ref=m.id ORDER BY revision DESC LIMIT 1
            ) r ON true
            JOIN #{S}.telegram_signals s ON s.revision_id=r.id
            WHERE s.instrument=$1 AND NOT m.backfilled
              AND m.published_at BETWEEN now() - interval '1 hour' AND now()
            ORDER BY m.published_at DESC, m.id DESC LIMIT 1
          SQL
        end
      end

      def position_watches(owner)
        @store.with do |db|
          db.exec_params(<<~SQL, [owner!(owner)]).to_a
            SELECT w.unique_code, w.sub_position_id, w.created_at, p.status, p.instrument, p.side, p.last_seen_at
            FROM #{S}.position_watches w JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
            WHERE w.owner_ref=$1 ORDER BY w.created_at, w.unique_code, w.sub_position_id
          SQL
        end
      end

      def position_watch(owner, code, position, remove:)
        owner = owner!(owner)
        @store.with do |db|
          params = [owner, code, position]
          if remove
            result = db.transaction do
              lock_owner(db, owner)
              removed = db.exec_params(<<~SQL, params)
                DELETE FROM #{S}.position_watches w USING #{S}.lead_position_states p
                WHERE w.owner_ref=$1 AND w.unique_code=$2 AND w.sub_position_id=$3
                  AND p.unique_code=w.unique_code AND p.sub_position_id=w.sub_position_id
                  AND (w.plan IS NULL OR p.status='closed')
              SQL
              protected_watch = db.exec_params(<<~SQL, params).first
                SELECT 1 FROM #{S}.position_watches
                WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3 AND plan IS NOT NULL
              SQL
              protected_watch ? nil : { "removed" => removed.cmd_tuples.positive? }
            end
            next result
          end
          db.transaction do
            # The same lock as subscriptions: both count against what one owner may ask the watcher to follow.
            db.exec_params("SELECT pg_advisory_xact_lock(hashtext('lead_watch:subscriptions'))", [])
            lock_owner(db, owner)
            next if acceptance_cancelled?(db, params)

            existing = db.exec_params("SELECT 1 FROM #{S}.position_watches WHERE owner_ref=$1 AND unique_code=$2 AND sub_position_id=$3", params).ntuples.positive?
            unless existing
              mine = Integer(db.exec_params(<<~SQL, [owner]).first["count"], 10)
                SELECT count(*) FROM #{S}.position_watches w
                JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
                WHERE w.owner_ref=$1 AND #{WATCHED_POSITION}
              SQL
              raise Limit, "position_watch_limit" if mine >= MAX_SUBSCRIPTIONS_PER_OWNER
            end
            db.exec_params(<<~SQL, params + [@clock.call.iso8601(6)]).first
              INSERT INTO #{S}.position_watches (owner_ref, unique_code, sub_position_id)
              SELECT s.owner_ref, p.unique_code, p.sub_position_id
              FROM #{S}.lead_position_states p
              JOIN #{S}.lead_watch_subscriptions s USING (unique_code)
              WHERE s.owner_ref=$1 AND p.unique_code=$2 AND p.sub_position_id=$3
                AND p.status='open' AND NOT p.hidden
                AND p.last_seen_at BETWEEN $4::timestamptz - interval '10 minutes' AND $4::timestamptz
              FOR SHARE OF p, s
              ON CONFLICT (owner_ref, unique_code, sub_position_id)
                DO UPDATE SET unique_code=EXCLUDED.unique_code
              RETURNING unique_code, sub_position_id, created_at
            SQL
          end
        end
      end

      # Every trader someone subscribed to, oldest subscription first: the watcher adds these
      # to its configured list, so the earliest wishes win when capacity runs out.
      def subscribed_traders
        @store.with do |db|
          db.exec(<<~SQL).map { |row| row["unique_code"] }
            SELECT unique_code FROM (
              SELECT unique_code, created_at FROM #{S}.lead_watch_subscriptions
              UNION ALL
              SELECT w.unique_code, w.created_at FROM #{S}.position_watches w
              JOIN #{S}.lead_position_states p USING (unique_code, sub_position_id)
              WHERE #{WATCHED_POSITION}
            ) subscriptions GROUP BY unique_code ORDER BY min(created_at), unique_code
          SQL
        end
      end

      # Undelivered notifications still inside the delivery window, oldest first. News about a
      # trader (`opened`, `loss_streak`) is handed out only while the owner still follows that
      # trader; a `suggestion` is about a trader the owner does not follow yet. `subscribed`
      # says whether the owner follows the trader now, so a consumer can offer the right button.
      # A consumer acknowledges each one it handled.
      #
      # `opening` keeps the original two views: true is openings only, false the plain feed
      # (loss streaks and suggestions); `kinds` names the kinds outright. With `wait_for_quote`
      # an opening is held back for QUOTE_GRACE_SECONDS until the watcher has kept its quote.
      def pending(limit: MAX_BATCH, opening: nil, kinds: nil, wait_for_quote: false)
        raise ArgumentError, "limit must be 1..#{MAX_BATCH}" unless limit.is_a?(Integer) && (1..MAX_BATCH).cover?(limit)
        kinds ||= opening.nil? ? KINDS : (opening ? %w[opened] : PLAIN_KINDS)
        raise ArgumentError, "kinds must be among #{KINDS.join(', ')}" unless kinds.is_a?(Array) && (kinds - KINDS).empty?
        now = @clock.call
        quote_deadline = wait_for_quote ? now - QUOTE_GRACE_SECONDS : now + 1
        @store.with do |db|
          db.exec_params(
            "SELECT n.id, n.kind, n.owner_ref, n.unique_code, n.payload, n.created_at, COALESCE(s.label, n.payload->>'label') AS label, " \
            "s.owner_ref IS NOT NULL AS subscribed, e.sub_position_id, e.instrument, e.side, e.leverage, e.open_price, e.size, e.margin, " \
            "e.exchange_opened_at, e.observed_at, round(EXTRACT(EPOCH FROM e.observed_at - e.exchange_opened_at)::numeric, 3) AS detection_lag_seconds, " \
            "q.status AS quote_status, q.reason AS quote_reason, q.last AS quote_last, q.bid AS quote_bid, q.ask AS quote_ask, " \
            "q.exchange_updated_at AS quote_exchange_updated_at, q.fetched_at AS quote_fetched_at, " \
            "CASE WHEN n.kind = 'closed' THEN (SELECT o.id FROM #{S}.lead_watch_notifications o JOIN #{S}.lead_position_events oe ON oe.id = o.event_id " \
            "WHERE o.owner_ref = n.owner_ref AND o.kind = 'opened' AND oe.unique_code = n.unique_code AND oe.sub_position_id = e.sub_position_id " \
            "ORDER BY o.id LIMIT 1) END AS opening_id " \
            "FROM #{S}.lead_watch_notifications n LEFT JOIN #{S}.lead_position_events e ON e.id = n.event_id " \
            "LEFT JOIN #{S}.lead_event_quotes q ON q.event_id = e.id " \
            "LEFT JOIN #{S}.lead_watch_subscriptions s ON s.owner_ref = n.owner_ref AND s.unique_code = n.unique_code " \
            "LEFT JOIN #{S}.lead_watch_deliveries d ON d.notification_id = n.id " \
            "WHERE d.notification_id IS NULL AND n.created_at > $1 AND (n.kind = 'suggestion' OR s.owner_ref IS NOT NULL " \
            "OR (n.kind = 'closed' AND EXISTS (SELECT 1 FROM #{S}.position_watches w WHERE w.owner_ref = n.owner_ref " \
            "AND w.unique_code = n.unique_code AND w.sub_position_id = e.sub_position_id))) " \
            "AND n.kind = ANY($3::text[]) AND (n.kind <> 'opened' OR q.event_id IS NOT NULL OR n.created_at < $4) " \
            "ORDER BY n.id LIMIT $2",
            [(now - DELIVERY_WINDOW_SECONDS).iso8601(6), limit, "{#{kinds.join(',')}}", quote_deadline.iso8601(6)]
          ).map { |row| row.merge("payload" => JSON.parse(row["payload"]), "subscribed" => row["subscribed"] == "t") }
        end
      end

      # Whether `owner` follows `unique_code` now.
      def subscribed?(owner, unique_code)
        owner = owner!(owner)
        @store.with do |db|
          db.exec_params("SELECT 1 FROM #{S}.lead_watch_subscriptions WHERE owner_ref = $1 AND unique_code = $2", [owner, unique_code.to_s]).ntuples.positive?
        end
      end

      # Records what the consumer did with each notification. Unknown ids are refused; an id
      # already acknowledged keeps its first outcome. Returns how many were newly recorded.
      def acknowledge(acks, opening: nil, kinds: nil)
        raise ArgumentError, "acks must be a list of 1..#{MAX_BATCH}" unless acks.is_a?(Array) && (1..MAX_BATCH).cover?(acks.size)
        rows = acks.map do |ack|
          raise ArgumentError, "each ack needs id and outcome" unless ack.is_a?(Hash) && (ack.keys - %w[id outcome]).empty?
          id = ack["id"]
          raise ArgumentError, "ack id must be a positive integer" unless id.is_a?(Integer) && id.positive?
          raise ArgumentError, "outcome must be one of #{OUTCOMES.join(', ')}" unless OUTCOMES.include?(ack["outcome"])
          [id, ack["outcome"]]
        end
        at = @clock.call.iso8601(6)
        kinds ||= opening.nil? ? KINDS : (opening ? %w[opened] : PLAIN_KINDS)
        @store.with do |db|
          db.transaction do
            known = db.exec_params("SELECT id FROM #{S}.lead_watch_notifications WHERE id = ANY($1::bigint[]) AND kind = ANY($2::text[])", ["{#{rows.map(&:first).join(',')}}", "{#{kinds.join(',')}}"])
                      .map { |row| Integer(row["id"], 10) }
            missing = rows.map(&:first) - known
            raise ArgumentError, "unknown notification #{missing.first}" unless missing.empty?
            rows.sum do |id, outcome|
              # An opening that reached its owner keeps the position's latest known mark: the price then.
              db.exec_params(<<~SQL, [id, outcome, at]).cmd_tuples
                INSERT INTO #{S}.lead_watch_deliveries (notification_id, outcome, acknowledged_at, mark_price, mark_seen_at)
                SELECT n.id, $2, $3, m.mark_price, m.last_seen_at FROM #{S}.lead_watch_notifications n
                LEFT JOIN #{S}.lead_position_events e ON e.id = n.event_id
                LEFT JOIN #{S}.lead_position_states m ON m.unique_code = e.unique_code AND m.sub_position_id = e.sub_position_id
                  AND m.mark_price IS NOT NULL AND n.kind = 'opened' AND $2 = 'sent'
                WHERE n.id = $1
                ON CONFLICT (notification_id) DO NOTHING
              SQL
            end
          end
        end
      end

      class Limit < StandardError; end
      class Unobservable < StandardError; end

      # The trader's 90-day record for a consumer to show next to a subscription.
      def summary(unique_code)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        observable { @okx.trader_summary(unique_code) }
      end

      def activity(unique_code, windows: true)
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(unique_code.to_s)
        observable { @okx.trader_activity(unique_code, windows: windows) }
      end

      private

      # OKX answers 59269 for a trader it does not serve: watching or summarising would be in vain.
      def observable
        yield
      rescue OkxLeadTraders::Error => error
        raise Unobservable, error.message if error.message.include?("59269")
        raise
      end

      def owner!(owner)
        raise ArgumentError, "owner reference is invalid" unless OWNER.match?(owner.to_s)
        owner.to_s
      end
    end
  end
end
