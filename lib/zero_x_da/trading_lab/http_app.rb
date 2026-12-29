# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require "uri"
require_relative "replay"
require_relative "okx_lead_traders"
require_relative "leaderboard_cache"
require_relative "copy_replay"
require_relative "copy_quotes"
require_relative "replay_errors"
require_relative "copy_replay_jobs"
require_relative "research_store"
require_relative "research_targets"
require_relative "market_tick_store"
require_relative "telegram_signal_store"
require_relative "lead_watch_store"
require_relative "lead_watch_notifications"
require_relative "prism_watch"
require_relative "okx_market_context"
require_relative "okx_quotes"
require_relative "lead_screen_store"
require_relative "paper_bank"
require_relative "quant_board"
require_relative "quant_hints"
require_relative "quant_scores"
require_relative "deploy_environment"

module ZeroXDA
  module TradingLab
    class HTTPApp
      MAX_BYTES = 65_536
      HEADERS = { "content-type" => "application/json; charset=utf-8", "cache-control" => "no-store" }.freeze

      LEADERS_PATH = "/v1/leaders/okx"
      COPY_PATH = "/v1/paper/copy-replays"
      COPY_JOBS_PATH = "/v1/paper/copy-replay-jobs"
      COPY_JOB_PATH = %r{\A/v1/paper/copy-replay-jobs/([0-9a-f]{32})\z}
      REPLAY_PATH = "/v1/paper/replays"
      RUNS_PATH = "/v1/research/runs"
      MARKET_SESSIONS_PATH = "/v1/market/sessions"
      MARKET_QUOTE_PATH = "/v1/market/quote"
      MARKET_CONTEXT_PATH = "/v1/market/context"
      SIGNAL_RATINGS_PATH = "/v1/signals/telegram/ratings"
      SIGNAL_MESSAGES_PATH = "/v1/signals/telegram/messages"
      WATCH_EVENTS_PATH = "/v1/watch/leaders/events"
      WATCH_LAG_PATH = "/v1/watch/leaders/lag"
      WATCH_STATUS_PATH = "/v1/watch/leaders/status"
      WATCH_POSITIONS_PATH = "/v1/watch/leaders/positions"
      SCREEN_PATH = "/v1/screen/leaders"
      BANK_PATH = "/v1/paper/bank"
      QUANT_PATH = "/v1/paper/quant"
      QUANT_HINT_PATH = "/v1/paper/quant/hint"
      POSITION_WATCHES_PATH = "/v1/watch/position-subscriptions"
      POSITION_WATCH_PATH = %r{\A/v1/watch/position-subscriptions/([0-9A-Za-z]{16}|[0-9]{18})/([0-9]{1,24})\z}
      SUBSCRIPTION_REPLAY_PATH = "/v1/watch/subscription-replay"
      WATCH_SUBSCRIPTIONS_PATH = "/v1/watch/subscriptions"
      WATCH_SUBSCRIPTION_PATH = %r{\A/v1/watch/subscriptions/((?:[0-9A-Za-z]{16}|[0-9]{18}))\z}
      RECOMMENDATION_HIDES_PATH = "/v1/watch/recommendation-hides"
      RECOMMENDATION_HIDE_PATH = %r{\A/v1/watch/recommendation-hides/([0-9A-Za-z]{16}|[0-9]{18})\z}
      WATCH_NOTIFICATIONS_PATH = "/v1/watch/notifications"
      PRISM_ACKS_PATH = "/v1/watch/prism-notifications/acks"
      WATCH_ACKS_PATH = "/v1/watch/notifications/acks"
      WATCH_TRADER_SUMMARY_PATH = %r{\A/v1/watch/traders/((?:[0-9A-Za-z]{16}|[0-9]{18}))/summary\z}
      WATCH_TRADER_ACTIVITY_PATH = %r{\A/v1/watch/traders/((?:[0-9A-Za-z]{16}|[0-9]{18}))/activity\z}
      WATCH_TRADER_SCORECARD_PATH = %r{\A/v1/watch/traders/((?:[0-9A-Za-z]{16}|[0-9]{18}))/scorecard\z}
      WATCH_TRADER_TRADES_PATH = %r{\A/v1/watch/traders/((?:[0-9A-Za-z]{16}|[0-9]{18}))/trades\z}
      TRADES_INSTRUMENT = /\A[A-Z0-9]{1,20}(?:-[A-Z0-9]{1,20}){0,3}\z/
      PRISM_TARGETS_PATH = "/v1/watch/prism-targets"
      PRISM_NOTIFICATIONS_PATH = "/v1/watch/prism-notifications"
      PAPER_ACTIVITY_PATH = "/v1/watch/paper-activity"
      FOLLOW_BUDGET_PATH = "/v1/watch/budget"
      WATCH_JOURNAL_PATH = "/v1/watch/journal"
      FOCUS_PATH = %r{\A/v1/watch/openings/([1-9]\d{0,17})/(focus|accept)\z}
      OPENING_PATH = %r{\A/v1/watch/openings/([1-9]\d{0,17})\z}
      WATCH_DECISION_PATH = %r{\A/v1/watch/journal/([1-9]\d{0,17})\z}
      RUN_PATH = %r{\A/v1/research/runs/([1-9]\d{0,17})\z}
      MAX_QUERY_BYTES = 512

      def initialize(token: ENV.fetch("TRADING_LAB_SERVICE_TOKEN"), leaders: nil, leaders_cache: LeaderboardCache.new,
                     positions_cache: LeaderboardCache.new(ttl_seconds: 300, max_entries: 32), quotes: CopyQuotes.new,
                     copies_cache: LeaderboardCache.new(ttl_seconds: 300, max_entries: 32), store: ResearchStore.from_env,
                     environment: DeployEnvironment.from_env, copy_jobs: CopyReplayJobs.new, market_quotes: OkxQuotes.new,
                     market_context: OkxMarketContext.new, replay_errors: ReplayErrors.from_env, clock: -> { Time.now.utc },
                     quant: nil, hints: nil)
        raise ArgumentError, "TRADING_LAB_SERVICE_TOKEN is required" if token.to_s.empty?
        @token = token.to_s
        @clock = clock
        # /health names the deployment target only when one was declared, so an operator can
        # tell a development origin from production before giving a bot its token.
        environment = DeployEnvironment.validate(environment)
        @health = environment ? { status: "ok", environment: environment } : { status: "ok" }
        @leaders = leaders || (store ? OkxLeadTraders.coordinated(store.independent_connection) : OkxLeadTraders.new)
        @leaders_cache = leaders_cache
        @positions_cache = positions_cache
        @quotes = quotes
        @market_quotes = market_quotes
        @market_context = market_context
        @activity_cache = LeaderboardCache.new(ttl_seconds: 600, max_entries: 128)
        @copies_cache = copies_cache
        @store = store
        @copy_jobs = copy_jobs
        @replay_errors = replay_errors
        @quant = quant
        @hints = hints
        @hints_cache = LeaderboardCache.new(ttl_seconds: 15, max_entries: 1)
        # Every request reads all scored windows, and a new one appears every five minutes.
        @quant_cache = LeaderboardCache.new(ttl_seconds: 15, max_entries: 1)
      end

      def call(env)
        return reply(200, @health) if env["REQUEST_METHOD"] == "GET" && env["PATH_INFO"] == "/health"
        route = [env["REQUEST_METHOD"], env["PATH_INFO"]]
        run_id = route.first == "GET" && RUN_PATH.match(route.last)&.captures&.first
        job_id = route.first == "GET" && COPY_JOB_PATH.match(route.last)&.captures&.first
        position_watch = %w[PUT DELETE].include?(route.first) && POSITION_WATCH_PATH.match(route.last)
        subscription = %w[PUT DELETE].include?(route.first) && WATCH_SUBSCRIPTION_PATH.match(route.last)&.captures&.first
        hidden_code = %w[PUT DELETE].include?(route.first) && RECOMMENDATION_HIDE_PATH.match(route.last)&.captures&.first
        summary_code = route.first == "GET" && WATCH_TRADER_SUMMARY_PATH.match(route.last)&.captures&.first
        scorecard_code = route.first == "GET" && WATCH_TRADER_SCORECARD_PATH.match(route.last)&.captures&.first
        trades_code = route.first == "GET" && WATCH_TRADER_TRADES_PATH.match(route.last)&.captures&.first
        activity_code = route.first == "GET" && WATCH_TRADER_ACTIVITY_PATH.match(route.last)&.captures&.first
        focus = route.first == "PUT" && FOCUS_PATH.match(route.last)
        cancelled = route.first == "DELETE" && FOCUS_PATH.match(route.last)&.then { |match| match[1] if match[2] == "accept" }
        opening_id = route.first == "GET" && OPENING_PATH.match(route.last)&.captures&.first
        decision_id = route.first == "PUT" && WATCH_DECISION_PATH.match(route.last)&.captures&.first
        known = [["POST", SUBSCRIPTION_REPLAY_PATH], ["GET", POSITION_WATCHES_PATH], ["POST", COPY_JOBS_PATH], ["POST", REPLAY_PATH], ["GET", LEADERS_PATH], ["POST", COPY_PATH], ["GET", RUNS_PATH],
                 ["GET", MARKET_SESSIONS_PATH], ["GET", MARKET_QUOTE_PATH], ["GET", MARKET_CONTEXT_PATH], ["GET", SIGNAL_RATINGS_PATH], ["GET", SIGNAL_MESSAGES_PATH],
                 ["GET", WATCH_EVENTS_PATH], ["GET", WATCH_LAG_PATH], ["GET", WATCH_STATUS_PATH], ["GET", WATCH_POSITIONS_PATH], ["GET", SCREEN_PATH], ["GET", BANK_PATH], ["GET", QUANT_PATH], ["GET", QUANT_HINT_PATH], ["GET", WATCH_SUBSCRIPTIONS_PATH],
                 ["GET", RECOMMENDATION_HIDES_PATH], ["GET", WATCH_NOTIFICATIONS_PATH], ["POST", WATCH_ACKS_PATH], ["POST", PRISM_ACKS_PATH],
                 ["GET", PRISM_TARGETS_PATH], ["GET", PRISM_NOTIFICATIONS_PATH], ["GET", WATCH_JOURNAL_PATH], ["GET", PAPER_ACTIVITY_PATH], ["GET", FOLLOW_BUDGET_PATH], ["PUT", FOLLOW_BUDGET_PATH]].include?(route)
        return reply(404, error: "not_found") unless known || focus || cancelled || opening_id || position_watch || run_id || job_id || subscription || summary_code || scorecard_code || trades_code || activity_code || decision_id || hidden_code
        # Public trader codes only, no owner. The service has no public route in production, so the Prism
        # scheduler on the same private network reads this without a credential of its own.
        return reply(200, status: "ok", data: { "traders" => research_targets.all }) if route.last == PRISM_TARGETS_PATH
        authorization = env["HTTP_AUTHORIZATION"].to_s
        provided = authorization.delete_prefix("Bearer ")
        return reply(401, error: "unauthorized") unless authorization.start_with?("Bearer ") && secure_equal?(provided, @token)
        return subscription_replay(env) if route.last == SUBSCRIPTION_REPLAY_PATH
        if cancelled
          data = watch_notifications_store.cancel_acceptance(env["HTTP_X_TRADING_WATCH_OWNER"], cancelled)
          return data ? reply(200, status: "ok", data: data) : reply(404, error: "opening_not_found")
        end
        if focus
          watches = watch_notifications_store
          owner = env["HTTP_X_TRADING_WATCH_OWNER"]
          accept = focus[2] == "accept"
          opening = watches.focus_opening(owner, focus[1])
          return accept ? reply(404, error: "opening_not_found") : reply(409, error: "position_unavailable") unless opening

          instrument = opening.fetch("instrument")
          market = watches.focus_market(instrument)
          plan = watches.follow_plan(owner, opening, market, accept: accept)
          return reply(404, error: "opening_not_found") if accept && !plan

          data = opening.slice("unique_code", "sub_position_id", "instrument").merge(
            "market" => market, "channel_signal" => watches.recent_channel_signal(instrument), "plan" => plan
          )
          data["accepted"] = %w[go reduced].include?(plan["verdict"]) if accept
          return reply(200, status: "ok", data: data)
        end
        if opening_id
          status = watch_notifications_store.opening_status(env["HTTP_X_TRADING_WATCH_OWNER"], opening_id)
          return reply(404, error: "opening_not_found") unless status
          return reply(200, status: "ok", data: status)
        end
        if route.last == PAPER_ACTIVITY_PATH
          return reply(200, status: "ok", data: watch_notifications_store.paper_activity(env["HTTP_X_TRADING_WATCH_OWNER"]))
        end
        if route.last == FOLLOW_BUDGET_PATH
          watches = watch_notifications_store
          owner = env["HTTP_X_TRADING_WATCH_OWNER"]
          case route.first
          when "GET" then return reply(200, status: "ok", data: watches.budget_view(owner))
          when "PUT"
            raw = env.fetch("rack.input").read(MAX_QUERY_BYTES + 1)
            return reply(413, error: "payload_too_large") if raw.bytesize > MAX_QUERY_BYTES
            document = JSON.parse(raw)
            raise ArgumentError, "body must be {\"budget\": \"<USDT>\"}" unless document.is_a?(Hash) && document.keys == ["budget"]
            return reply(200, status: "ok", data: { "budget" => watches.set_budget(owner, document["budget"]) })
          end
        end
        if route.last == POSITION_WATCHES_PATH
          return reply(200, status: "ok", data: { "subscriptions" => watch_notifications_store.position_watches(env["HTTP_X_TRADING_WATCH_OWNER"]) })
        end
        if position_watch
          data = watch_notifications_store.position_watch(env["HTTP_X_TRADING_WATCH_OWNER"], *position_watch.captures,
                                                          remove: route.first == "DELETE")
          return data ? reply(200, status: "ok", data: data) : reply(409, error: "position_unavailable")
        end
        if job_id
          job = @copy_jobs.get(env["HTTP_X_TRADING_REPLAY_OWNER"], job_id)
          return job ? reply(200, status: "ok", data: job) : reply(404, error: "copy_job_not_found")
        end
        return stored_run(Integer(run_id, 10)) if run_id
        return stored_runs(env["QUERY_STRING"].to_s) if route.last == RUNS_PATH
        return market_sessions(env["QUERY_STRING"].to_s) if route.last == MARKET_SESSIONS_PATH
        return market_quote(env["QUERY_STRING"].to_s) if route.last == MARKET_QUOTE_PATH
        return market_context(env["QUERY_STRING"].to_s) if route.last == MARKET_CONTEXT_PATH
        return screening(env["QUERY_STRING"].to_s) if route.last == SCREEN_PATH
        return paper_bank(env["QUERY_STRING"].to_s) if route.last == BANK_PATH
        return quant_board if route.last == QUANT_PATH
        return quant_hint if route.last == QUANT_HINT_PATH
        return signals(route.last, env["QUERY_STRING"].to_s) if [SIGNAL_RATINGS_PATH, SIGNAL_MESSAGES_PATH].include?(route.last)
        return watch(route.last, env["QUERY_STRING"].to_s) if [WATCH_EVENTS_PATH, WATCH_LAG_PATH, WATCH_STATUS_PATH, WATCH_POSITIONS_PATH].include?(route.last)
        return watch_recommendation_hides(env, hidden_code) if hidden_code || route.last == RECOMMENDATION_HIDES_PATH
        return watch_subscriptions(env, subscription) if subscription || route.last == WATCH_SUBSCRIPTIONS_PATH
        return watch_notifications(env["QUERY_STRING"].to_s) if route.last == WATCH_NOTIFICATIONS_PATH
        return reply(200, status: "ok", data: watch_notifications_store.summary(summary_code)) if summary_code
        return trader_scorecard(scorecard_code, env["QUERY_STRING"].to_s) if scorecard_code
        return trader_trades(trades_code, env["QUERY_STRING"].to_s) if trades_code
        return trader_activity(activity_code, env["QUERY_STRING"].to_s) if activity_code
        return watch_prism(route.last, env) if [PRISM_NOTIFICATIONS_PATH, WATCH_JOURNAL_PATH].include?(route.last)
        correlation = env["HTTP_X_CORRELATION_ID"]
        if route.first == "GET"
          return observe_okx("leaderboard", correlation) { leaders(env["QUERY_STRING"].to_s) }
        end
        raw = env.fetch("rack.input").read(MAX_BYTES + 1)
        return reply(413, error: "payload_too_large") if raw.bytesize > MAX_BYTES
        document = JSON.parse(raw)
        return submit_copy_job(document, env["HTTP_X_TRADING_REPLAY_OWNER"], correlation) if route.last == COPY_JOBS_PATH
        return watch_decision(env, decision_id, document) if decision_id
        return watch_acknowledge(document, opening: route.last == PRISM_ACKS_PATH) if [WATCH_ACKS_PATH, PRISM_ACKS_PATH].include?(route.last)
        return observe_okx("copy_replay", correlation) { copy_replay(document) } if route.last == COPY_PATH
        return reply(422, error: "invalid_request") unless document.is_a?(Hash) && document.key?("events") && (document.keys - %w[events options experiment]).empty?
        experiment = experiment(document)
        options = document.fetch("options", {})
        result = Replay.call(document["events"], options)
        portfolio = result.slice("ending_cash", "equity", "open_positions")
        run = record(kind: "paper_replay", options: options, input: document["events"], result: result, portfolio: portfolio, experiment: experiment)
        reply(200, { status: "ok", data: result }.merge(run))
      rescue PrismWatch::Conflict
        reply(409, error: "research_decision_already_recorded")
      rescue CopyReplayJobs::Busy
        reply(503, error: "copy_jobs_busy")
      rescue LeadWatchNotifications::Limit => error
        reply(409, error: error.message)
      rescue LeadWatchNotifications::Unobservable
        reply(422, error: "trader_unobservable")
      rescue ResearchStore::Unavailable
        reply(503, error: "store_unavailable")
      rescue JSON::ParserError
        reply(400, error: "invalid_json")
      rescue OkxLeadTraders::RateLimited
        reply(503, error: "upstream_rate_limited")
      rescue OkxLeadTraders::Error
        reply(502, error: "upstream_unavailable")
      rescue ArgumentError, KeyError => error
        reply(422, error: "invalid_request", message: error.message)
      end

      private

      def observe_okx(operation, correlation)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield
      rescue OkxPublic::Error, CopyQuotes::BudgetExceeded => error
        @replay_errors&.report(operation, correlation, started, error)
        raise
      end

      def validate_copy_document!(document)
        valid = document.is_a?(Hash) && document["unique_code"].is_a?(String) && (document.keys - %w[unique_code options experiment]).empty?
        raise ArgumentError, "invalid copy replay request" unless valid
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(document["unique_code"])
        experiment(document)
        CopyReplay.new(document.fetch("options", {}))
      end

      def submit_copy_job(document, owner, correlation)
        validate_copy_document!(document)
        key = JSON.generate([document["unique_code"], document.fetch("options", {}).sort, document["experiment"]])
        job = @copy_jobs.submit(owner, key) { copy_job_result(document, correlation) }
        reply(202, status: "ok", data: job)
      end

      def copy_job_result(document, correlation)
        status, _, body = observe_okx("copy_replay", correlation) { copy_replay(document) }
        payload = JSON.parse(body.join)
        status == 200 ? { "data" => payload.fetch("data") } : { "error" => payload.fetch("error") }
      rescue ResearchStore::Unavailable
        { "error" => "store_unavailable" }
      rescue OkxLeadTraders::RateLimited
        { "error" => "upstream_rate_limited" }
      rescue OkxPublic::TransientError
        { "error" => "upstream_unavailable" }
      rescue OkxLeadTraders::Error => error
        { "error" => "upstream_data_error", "diagnostic" => error.diagnostic }
      rescue ArgumentError, KeyError
        { "error" => "invalid_request" }
      end

      # Paper copy of a lead trader's real closed OKX positions; nothing is ordered. Quoting a
      # copy reads many candle pages, so the computed result is cached for the positions'
      # lifetime. Recording is kept out of that cached computation: a write that failed is
      # retried by the next identical request instead of a null run_id being served for the
      # whole TTL, and a write that succeeded is reused, so one computation is one row.
      def copy_replay(document)
        valid = document.is_a?(Hash) && document["unique_code"].is_a?(String) && (document.keys - %w[unique_code options experiment]).empty?
        return reply(422, error: "invalid_request") unless valid
        code = document["unique_code"]
        raise ArgumentError, "unique_code is invalid" unless OkxLeadTraders::UNIQUE_CODE.match?(code)
        experiment = experiment(document)
        options = document.fetch("options", {})
        replay = CopyReplay.new(options)
        key = JSON.generate([code, options.transform_keys(&:to_s).sort, experiment])
        entry = @copies_cache.fetch(key) do
          history = @positions_cache.fetch(code) { @leaders.position_history(code) }
          available = history.fetch("positions")
          positions = replay.select(available)
          quotes = replay.quoted? ? @quotes.call(positions, replay.delay_ms) : nil
          result = replay.call(positions, quotes)
          result["history_coverage"] = history.fetch("coverage").merge(
            "selected" => positions.size, "excluded_by_selection" => available.size - positions.size,
            "selection" => "latest_by_open_time", "simulated_period" => result.fetch("period"),
            "copied" => result.fetch("copied"), "rejected" => result.fetch("rejected"),
            "missing_fill_quotes" => replay.quoted? ? result.fetch("rejections").fetch("no_quote", 0) : nil
          )
          portfolio = { "ending_cash" => result["equity"], "equity" => result["equity"], "open_positions" => {} }
          { data: { "unique_code" => code, "positions_available" => available.size }.merge(result), lock: Mutex.new, run_id: nil,
            run: { kind: "copy_replay", subject: code, options: options, input: positions, result: result, portfolio: portfolio, experiment: experiment } }
        end
        run = entry[:lock].synchronize do
          recorded = entry[:run_id] ? { run_id: entry[:run_id] } : record(**entry[:run])
          entry[:run_id] ||= recorded[:run_id]
          recorded
        end
        reply(200, { status: "ok", data: entry[:data] }.merge(run))
      end

      def experiment(document)
        name = document["experiment"]
        ResearchStore.validate_experiment(name)
        raise ResearchStore::Unavailable, "no store" if name && !@store
        name
      end

      # A simulation that cannot be stored is still a valid answer: it is returned with a null
      # run_id instead of being thrown away. Without a configured store nothing is added.
      def record(**run)
        return {} unless @store
        { run_id: @store.record_run(**run) }
      rescue ResearchStore::Unavailable
        raise if run[:experiment]
        { run_id: nil }
      end

      def stored_runs(raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - %w[kind subject experiment limit before]).empty?
        filters = { kind: query["kind"], subject: query["subject"], experiment: query["experiment"] }
        filters[:limit] = whole(query["limit"], "limit") if query.key?("limit")
        filters[:before] = whole(query["before"], "before") if query.key?("before")
        reply(200, status: "ok", data: { "runs" => @store.runs(**filters) })
      end

      def stored_run(id)
        raise ResearchStore::Unavailable, "no store" unless @store
        run = @store.run(id)
        run ? reply(200, status: "ok", data: run) : reply(404, error: "not_found")
      end

      # The BTC five-minute paper experiment. Read-only, and nothing was ever ordered.
      def quant_board
        raise ResearchStore::Unavailable, "no store" unless @quant
        data = @quant_cache.fetch("board") do
          complete = @quant.complete?
          QuantBoard.call(@quant.windows, now: @clock.call, complete: complete)
        end
        reply(200, status: "ok", data: data)
      end

      # The paper hint of the open window, read fresh, and how the earlier ones ended.
      def quant_hint
        raise ResearchStore::Unavailable, "no store" unless @hints
        now = @clock.call
        summary = @hints_cache.fetch("summary") { @hints.summary(now) }
        reply(200, status: "ok", data: { "rules" => QuantHint.rules, "hint" => @hints.current(now) }.merge(summary))
      end

      # Coverage of the collected quotes: each session is one live connection, newest first.
      def market_sessions(raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.map(&:first).then { |keys| keys.uniq == keys && (keys - %w[limit]).empty? }
        limit = pairs.empty? ? 20 : whole(pairs.first.last, "limit")
        reply(200, status: "ok", data: { "sessions" => MarketTickStore.new(@store).sessions(limit: limit) })
      end

      # Collected Telegram calls: per-channel accuracy, or one channel's posts with every revision.
      def signals(path, raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        allowed = path == SIGNAL_RATINGS_PATH ? [] : %w[channel limit]
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - allowed).empty?
        store = TelegramSignalStore.new(@store)
        if allowed.empty?
          lag = TelegramSignalStore::MAX_LAG_SECONDS
          return reply(200, status: "ok", data: { "max_lag_seconds" => lag, "ratings" => store.ratings(max_lag_seconds: lag) })
        end
        channel = TelegramPreview.channel(query.fetch("channel") { raise ArgumentError, "channel is required" })
        limit = query.key?("limit") ? whole(query["limit"], "limit") : 20
        reply(200, status: "ok", data: { "messages" => store.messages(channel, limit: limit) })
      end

      # Read-only view of what the lead position watcher recorded. Events come oldest first and a
      # consumer keeps the last `id` it handled as `after`; `lag` says how late openings were seen.
      def watch(path, raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        allowed = { WATCH_EVENTS_PATH => %w[after limit unique_code kind], WATCH_POSITIONS_PATH => %w[limit unique_code status] }.fetch(path, [])
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - allowed).empty?
        store = LeadWatchStore.new(@store)
        return reply(200, status: "ok", data: { "lag" => store.lag }) if path == WATCH_LAG_PATH
        return reply(200, status: "ok", data: { "targets" => store.status }) if path == WATCH_STATUS_PATH
        code = query["unique_code"]
        raise ArgumentError, "unique_code is invalid" unless code.nil? || OkxLeadTraders::UNIQUE_CODE.match?(code)
        limit = query.key?("limit") ? whole(query["limit"], "limit") : 100
        if path == WATCH_POSITIONS_PATH
          return reply(200, status: "ok", data: { "positions" => with_quotes(store.positions(unique_code: code, status: query["status"], limit: limit)) })
        end
        events = store.events(after: query.key?("after") ? whole(query["after"], "after") : 0,
                              limit: limit, unique_code: code, kind: query["kind"])
        reply(200, status: "ok", data: { "events" => events })
      end

      # How successful following a lead trader has been for the follower, from the lab's own record.
      def subscription_replay(env)
        raw = env.fetch("rack.input").read(MAX_QUERY_BYTES + 1)
        return reply(413, error: "payload_too_large") if raw.bytesize > MAX_QUERY_BYTES
        data = JSON.parse(raw)
        valid = data.is_a?(Hash) && data.keys.sort == %w[budget days unique_code] &&
                data["budget"].is_a?(String) && /\A\d{1,7}(?:\.\d{1,2})?\z/.match?(data["budget"]) &&
                BigDecimal(data["budget"]).positive? && data["days"].is_a?(Integer) && (1..90).cover?(data["days"])
        raise ArgumentError, "invalid replay settings" unless valid
        code = data["unique_code"]
        row = watch_notifications_store.subscriptions(env["HTTP_X_TRADING_WATCH_OWNER"]).find { |sub| sub["unique_code"] == code }
        return reply(404, error: "subscription_not_found") unless row
        return reply(422, error: "insufficient_history") if data["days"] > row.fetch("replay_days").to_i
        to = [Time.parse(row.fetch("last_complete_read_at")), Time.now].min.utc
        replay = LeadWatchStore.new(@store).replay_frames(code, data["budget"], to - data["days"] * 86400, to)
        reply(200, status: "ok", data: replay)
      end

      def trader_scorecard(code, raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        raise ArgumentError, "no query parameters are accepted" unless raw_query.empty?
        reply(200, status: "ok", data: LeadWatchStore.new(@store).scorecard(code))
      end

      # One page of the trader's closed trades, newest close first, filtered by instrument (or its base),
      # side and period; `before` continues from the previous page's `next_before`.
      def trader_trades(code, raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        pairs = URI.decode_www_form(raw_query)
        names = pairs.map(&:first)
        raise ArgumentError, "only instrument, side, since and before are accepted" unless (names - %w[instrument side since before]).empty? && names.uniq.size == names.size
        query = pairs.to_h
        instrument = query["instrument"]
        raise ArgumentError, "invalid instrument" if instrument && !TRADES_INSTRUMENT.match?(instrument)
        raise ArgumentError, "side must be long or short" if query.key?("side") && !%w[long short].include?(query["side"])
        raise ArgumentError, "since must be 7d, 30d or 90d" if query.key?("since") && !LeadWatchStore::TRADE_PERIODS.key?(query["since"])
        before = query.key?("before") ? LeadWatchStore.parse_trade_cursor(query["before"]) : nil
        data = LeadWatchStore.new(@store).trades_page(code, now: @clock.call, instrument: instrument, side: query["side"], since: query["since"], before: before)
        reply(200, status: "ok", data: data)
      end

      # A trader's return over 7, 30 and 90 days and his latest position with its result (`windows=0`
      # reads only the position). Cached for ten minutes per trader and view: OKX's daily figures change
      # slowly and every read spends the per-IP allowance the watcher shares.
      def trader_activity(code, raw_query)
        pairs = URI.decode_www_form(raw_query)
        raise ArgumentError, "only windows=0 or windows=1 is accepted" unless pairs.empty? || (pairs.size == 1 && pairs.first.first == "windows" && %w[0 1].include?(pairs.first.last))
        windows = pairs.empty? || pairs.first.last == "1"
        data = @activity_cache.fetch([code, windows]) { watch_notifications_store.activity(code, windows: windows) }
        reply(200, status: "ok", data: data)
      end

      # The paper bank that follows the screener's choice, computed now from the watcher's evidence.
      def paper_bank(raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        raise ArgumentError, "no query parameters are accepted" unless raw_query.empty?
        bank = PaperBankStore.new(@store).bank
        bank ? reply(200, status: "ok", data: bank) : reply(404, error: "paper_bank_not_found")
      end

      # The latest screening of lead traders: who would have paid a follower, best first.
      def screening(raw_query)
        raise ResearchStore::Unavailable, "no store" unless @store
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - %w[limit]).empty?
        limit = query.key?("limit") ? whole(query["limit"], "limit") : LeadScreenStore::MAX_LIMIT
        reply(200, status: "ok", data: { "screening" => LeadScreenStore.new(@store).latest(limit: limit) })
      end

      # Each position whose contract is known carries the current OKX quote of that contract; a
      # position whose instrument OKX hides has `quote: null`. A quote that cannot be had is marked
      # `unavailable` and never fails the view.
      def with_quotes(positions)
        quotes = @market_quotes.quotes(positions.filter_map { |position| position["instrument"] })
        positions.map { |position| position.merge("quote" => position["instrument"] && quotes.fetch(position["instrument"])) }
      end

      # The current quote of one OKX instrument, with OKX's update time and its freshness.
      def market_quote(raw_query)
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        raise ArgumentError, "only instrument is accepted" unless pairs.size == 1 && pairs.first.first == "instrument"
        reply(200, status: "ok", data: @market_quotes.quote(OkxQuotes.instrument(pairs.first.last)))
      end

      # What the OKX market looks like around one contract: the 24 hour move, funding, open interest
      # and the long/short account ratio, from public OKX data. Facts only, no signal.
      def market_context(raw_query)
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        raise ArgumentError, "only instrument is accepted" unless pairs.size == 1 && pairs.first.first == "instrument"
        reply(200, status: "ok", data: @market_context.context(pairs.first.last))
      end

      def watch_recommendation_hides(env, code)
        raise ArgumentError, "no query parameters are accepted" unless env["QUERY_STRING"].to_s.empty?

        owner = env["HTTP_X_TRADING_WATCH_OWNER"]
        store = watch_notifications_store
        case env["REQUEST_METHOD"]
        when "GET"
          reply(200, status: "ok", data: { "hidden_traders" => store.recommendation_hides(owner) })
        when "DELETE"
          reply(200, status: "ok", data: store.restore_recommendation(owner, code))
        when "PUT"
          raw = env.fetch("rack.input").read(MAX_QUERY_BYTES + 1).to_s
          return reply(413, error: "payload_too_large") if raw.bytesize > MAX_QUERY_BYTES
          doc = raw.empty? ? {} : JSON.parse(raw)
          raise ArgumentError, "body may contain a label" unless doc.is_a?(Hash) && (doc.empty? || (doc.keys == ["label"] && doc["label"].is_a?(String)))
          reply(200, status: "ok", data: store.hide_recommendation(owner, code, label: doc["label"]))
        end
      end

      # One owner's subscriptions. The owner is an opaque reference (X-Trading-Watch-Owner, 64 hex)
      # the caller derives from its own user id; the lab never sees who it is.
      def watch_subscriptions(env, code)
        notifications = watch_notifications_store
        owner = env["HTTP_X_TRADING_WATCH_OWNER"]
        case env["REQUEST_METHOD"]
        when "GET"
          raise ArgumentError, "no query parameters are accepted" unless env["QUERY_STRING"].to_s.empty?
          reply(200, status: "ok", data: { "subscriptions" => notifications.subscriptions(owner) })
        when "PUT"
          raw = env.fetch("rack.input").read(MAX_QUERY_BYTES + 1)
          return reply(413, error: "payload_too_large") if raw.bytesize > MAX_QUERY_BYTES
          document = JSON.parse(raw)
          raise ArgumentError, "body must be {\"label\": ...}" unless document.is_a?(Hash) && document.keys == ["label"]
          reply(200, status: "ok", data: notifications.subscribe(owner, code, document["label"]))
        else
          reply(200, status: "ok", data: { "removed" => notifications.unsubscribe(owner, code) })
        end
      end

      # Openings that passed the freshness policy and are not yet acknowledged, for a consumer
      # that delivers them. Oldest first; each must be acknowledged once handled.
      def watch_notifications(raw_query)
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        reply(200, status: "ok", data: { "notifications" => watch_notifications_store.pending(limit: watch_limit(raw_query), opening: false) })
      end

      def watch_limit(raw_query)
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - %w[limit]).empty?
        query.key?("limit") ? whole(query["limit"], "limit") : LeadWatchNotifications::MAX_BATCH
      end

      def watch_prism(path, env)
        query = env["QUERY_STRING"].to_s
        return reply(414, error: "query_too_long") if query.bytesize > MAX_QUERY_BYTES
        if path == PRISM_NOTIFICATIONS_PATH
          limit, schema = prism_feed_query(query)
          return reply(200, status: "ok", data: { "notifications" => prism_watch.pending(limit: limit, schema: schema, close_version: env["HTTP_X_TRADING_WATCH_CLOSE_VERSION"] == "2" ? 2 : 1) })
        end
        limit = watch_limit(query)
        reply(200, status: "ok", data: { "decisions" => prism_watch.journal(owner: env["HTTP_X_TRADING_WATCH_OWNER"], limit: limit) })
      end

      # `limit` and, to ask for the schema 2 feed, `schema=2` (the default is the original feed).
      def prism_feed_query(raw_query)
        pairs = URI.decode_www_form(raw_query)
        query = pairs.to_h
        raise ArgumentError, "unknown or duplicate query parameter" unless pairs.size == query.size && (query.keys - %w[limit schema]).empty?
        schema = query.fetch("schema", "1")
        raise ArgumentError, "schema must be 1 or 2" unless %w[1 2].include?(schema)
        [query.key?("limit") ? whole(query["limit"], "limit") : LeadWatchNotifications::MAX_BATCH, Integer(schema, 10)]
      end

      def watch_decision(env, id, document)
        unless document.is_a?(Hash) && document.keys.sort == %w[decision reason]
          raise ArgumentError, "body requires decision and reason"
        end
        entry = prism_watch.record(owner: env["HTTP_X_TRADING_WATCH_OWNER"], id: id,
                                   decision: document.fetch("decision"), reason: document.fetch("reason"))
        entry ? reply(200, status: "ok", data: entry) : reply(404, error: "watch_notification_not_found")
      end

      def prism_watch
        raise ResearchStore::Unavailable, "no store" unless @store
        PrismWatch.new(@store)
      end

      def watch_acknowledge(document, opening:)
        raise ArgumentError, "body must be {\"acks\": [...]}" unless document.is_a?(Hash) && document.keys == ["acks"]
        reply(200, status: "ok", data: { "recorded" => watch_notifications_store.acknowledge(document["acks"], **(opening ? { kinds: LeadWatchNotifications::PRISM_KINDS } : { opening: false })) })
      end

      def research_targets
        raise ResearchStore::Unavailable, "no store" unless @store
        ResearchTargets.new(@store)
      end

      def watch_notifications_store
        raise ResearchStore::Unavailable, "no store" unless @store
        LeadWatchNotifications.new(@store, okx: @leaders, quotes: @market_quotes)
      end

      def whole(value, name)
        raise ArgumentError, "#{name} must be a whole number" unless /\A\d{1,18}\z/.match?(value.to_s)
        Integer(value, 10)
      end

      # Read-only public leaderboard. Options are validated by OkxLeadTraders before any upstream call.
      def leaders(raw_query)
        return reply(414, error: "query_too_long") if raw_query.bytesize > MAX_QUERY_BYTES
        pairs = URI.decode_www_form(raw_query)
        keys = pairs.map(&:first)
        raise ArgumentError, "duplicate query parameter" unless keys.uniq.size == keys.size
        options = pairs.to_h
        key = options.sort.map { |name, value| "#{name}=#{value}" }.join("&")
        reply(200, status: "ok", data: @leaders_cache.fetch(key) { @leaders.ranks(options) })
      end

      def secure_equal?(a, b)
        return false if a.empty? || a.bytesize != b.bytesize
        a.bytes.zip(b.bytes).reduce(0) { |value, (left, right)| value | (left ^ right) }.zero?
      end

      def reply(status, body)
        [status, HEADERS, [JSON.generate(body)]]
      end
    end
  end
end
