# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "bigdecimal"
require "time"
require_relative "okx_public"

module ZeroXDA
  module TradingLab
    # Read-only client for the public OKX lead trader leaderboard
    # (GET /api/v5/copytrading/public-lead-traders). It sends no credentials,
    # signs nothing and cannot place, copy or cancel orders.
    class OkxLeadTraders
      Error = OkxPublic::Error
      RateLimited = OkxPublic::RateLimited

      ORIGIN = OkxPublic::ORIGIN
      PATH = "/api/v5/copytrading/public-lead-traders"
      POSITIONS_PATH = "/api/v5/copytrading/public-subpositions-history"
      CURRENT_POSITIONS_PATH = "/api/v5/copytrading/public-current-subpositions"
      CURRENT_POSITIONS_LIMIT = 100
      PNL_PATH = "/api/v5/copytrading/public-pnl"
      STATS_PATH = "/api/v5/copytrading/public-stats"
      # OKX lastDays code for the last 90 days, the window the leaderboard ranks by.
      LAST_90_DAYS = "3"
      # OKX lastDays codes of the windows a person is shown: 7, 30 and 90 days.
      WINDOWS = { "7d" => "1", "30d" => "2", "90d" => "3" }.freeze
      # The newest rows of OKX's position history (its page maximum): the latest bet and the share won come from them.
      HISTORY_ROWS = 100
      MAX_POSITION_PAGES = 3
      SUB_POSITION_ID = /\A\d{1,24}\z/
      INSTRUMENT = /\A[A-Z0-9]{1,20}-[A-Z0-9]{2,10}-SWAP\z/
      # Documented limit: 5 requests per 2 seconds per IP.
      MIN_INTERVAL_SECONDS = 0.4
      MAX_BODY_BYTES = OkxPublic::MAX_BODY_BYTES
      SORT_TYPES = %w[overview pnl aum win_ratio pnl_ratio current_copy_trader_pnl].freeze
      MIN_LEAD_DAYS = { 7 => "1", 30 => "2", 90 => "3", 180 => "4" }.freeze
      OPTIONS = %w[sort state min_lead_days min_assets max_assets min_aum max_aum data_version page limit].freeze
      UNIQUE_CODE = /\A(?:[0-9A-Za-z]{16}|[0-9]{18})\z/
      # The trader's picture is shown only from OKX's own image host; anything else is dropped, not refused.
      AVATAR_URL = %r{\Ahttps://static\.okx\.com/[A-Za-z0-9/_.-]{1,200}\z}
      # The documented limit is per IP, so instances share one throttle by default.
      SHARED_THROTTLE = { lock: Mutex.new, last_request_at: nil }

      def self.default_transport
        OkxPublic.default_transport
      end

      # The same PostgreSQL advisory lock coordinates the API and watcher.
      # Hold it through the request so a stalled caller cannot bunch reserved slots.
      def self.coordinated(store, transport: default_transport)
        new(transport: lambda do |uri|
          store.with do |db|
            db.transaction do
              db.exec("SELECT pg_advisory_xact_lock(1847936502)")
              sleep(MIN_INTERVAL_SECONDS)
              transport.call(uri)
            end
          end
        end)
      end

      def initialize(transport: self.class.default_transport, clock: OkxPublic.monotonic, sleeper: ->(seconds) { sleep(seconds) }, throttle: SHARED_THROTTLE, origin: ORIGIN)
        @okx = OkxPublic.new(transport: transport, clock: clock, sleeper: sleeper, throttle: throttle, origin: origin,
                             min_interval: MIN_INTERVAL_SECONDS)
      end

      def ranks(options = {})
        query = query_for(options)
        normalize(get(PATH, query), query)
      end

      # Closed lead positions of the last 3 months (OKX public-subpositions-history), oldest first.
      # Reads at most MAX_POSITION_PAGES pages of 100, paging backwards with `after`.
      def positions(unique_code, max_pages: MAX_POSITION_PAGES)
        position_history(unique_code, max_pages: max_pages).fetch("positions")
      end

      # Exhaustion refers only to the public API, not to all of the trader’s activity.
      def position_history(unique_code, max_pages: MAX_POSITION_PAGES, include_realized: false)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        raise ArgumentError, "max_pages must be 1..#{MAX_POSITION_PAGES}" unless max_pages.is_a?(Integer) && (1..MAX_POSITION_PAGES).cover?(max_pages)
        rows = []
        seen_ids = {}
        excluded_without_close_time = 0
        excluded_without_close_price = 0
        closes = []
        after = nil
        pages_fetched = 0
        pagination = "page_limit_reached"
        previous_page = nil
        max_pages.times do
          query = { "instType" => "SWAP", "uniqueCode" => unique_code.to_s, "limit" => "100" }
          query["after"] = after if after
          data = @okx.data(POSITIONS_PATH, query, retry_transient: true)
          # Page length and cursor must use all API rows, including positions whose
          # final close time is not yet reported (even when a close price exists).
          ids = data.map do |row|
            raise Error, "OKX position belongs to another trader" unless row["uniqueCode"] == unique_code.to_s
            field(row, "subPosId", SUB_POSITION_ID)
          end
          page = data.sort_by { |row| row["subPosId"] }
          pages_fetched += 1
          # Some responses repeat the entire previous page despite a cursor. Keep the
          # already validated sample, explicitly disclose stalled coverage; conflicting
          # or partially overlapping pages still fail closed.
          if previous_page && !page.empty? && page == previous_page
            pagination = "pagination_stalled"
            break
          end
          data.zip(ids).each do |row, id|
            raise Error, "OKX returned duplicate positions" if seen_ids.key?(id)
            seen_ids[id] = true
            if row["closeTime"] == ""
              field(row, "openTime", /\A\d{13}\z/)
              excluded_without_close_time += 1
            else
              close_row = close(row, id)
              close_row["pnl_usdt"] = row["ccy"] == "USDT" ? optional_decimal(row, "pnl") : nil if include_realized
              closes << close_row
              # A close OKX reports without its average price confirms the close but cannot be
              # priced: it is kept as a close and left out of the priced positions.
              if row["closeAvgPx"] == ""
                excluded_without_close_price += 1
              else
                rows << position(row, unique_code.to_s)
              end
            end
          end
          if data.size < 100
            pagination = "exhausted"
            break
          end
          previous_page = page
          after = ids.min_by(&:to_i)
        end
        positions = rows.sort_by { |row| [row["opened_at_ms"], row["sub_position_id"].to_i] }
        { "positions" => positions, "closes" => closes.sort_by { |row| [row["closed_at_ms"], row["sub_position_id"].to_i] }, "coverage" => {
          "source" => "okx_public_closed_swap_positions", "source_window" => "last_3_months",
          "pages_fetched" => pages_fetched, "page_limit" => max_pages, "page_size" => 100,
          "pagination" => pagination,
          "total_history_known" => false,
          "retrieved" => positions.size, "unique_history_rows" => seen_ids.size,
          "excluded_without_close_time" => excluded_without_close_time,
          "excluded_without_close_price" => excluded_without_close_price,
          "retrieved_period" => { "from" => positions.map { |row| row["opened_at"] }.min,
                                  "to" => positions.map { |row| row["closed_at"] }.max }
        } }
      rescue Error => error
        error.stage ||= "position_history"
        raise
      end

      # The lead trader's open positions right now (OKX public-current-subpositions), public and
      # read-only. OKX serves some rows with their details hidden (blank instrument, price and
      # open time): they are kept, flagged `hidden`, because their sub-position id still tells a
      # new position from a known one. `complete` is false when the page is full, so a caller
      # cannot read a position's absence as a close.
      def current_positions(unique_code)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        query = { "instType" => "SWAP", "uniqueCode" => unique_code.to_s, "limit" => CURRENT_POSITIONS_LIMIT.to_s }
        rows = @okx.data(CURRENT_POSITIONS_PATH, query, retry_transient: true)
        seen = {}
        positions = rows.map do |row|
          current = current_position(row, unique_code.to_s)
          raise Error, "OKX returned duplicate positions" if seen.key?(current["sub_position_id"])
          seen[current["sub_position_id"]] = true
          current
        end
        { "positions" => positions.sort_by { |row| [row["opened_at_ms"] || 0, row["sub_position_id"].to_i] },
          "complete" => rows.size < CURRENT_POSITIONS_LIMIT }
      rescue Error => error
        error.stage ||= "current_positions"
        raise
      end

      # What became of one position: its close ("closed", as in `closes`), the position itself while it
      # is open ("open"), or nil when OKX lists it in neither. Both lists run from the newest id and
      # `after` starts below an id, so one row is enough to tell.
      def ending(unique_code, sub_position_id)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        raise ArgumentError, "sub_position_id is invalid" unless SUB_POSITION_ID.match?(sub_position_id.to_s)
        code = unique_code.to_s
        query = { "instType" => "SWAP", "uniqueCode" => code, "after" => (Integer(sub_position_id.to_s, 10) + 1).to_s, "limit" => "1" }
        find = lambda do |path|
          row = @okx.data(path, query, retry_transient: true).find { |item| item["subPosId"] == sub_position_id.to_s }
          raise Error, "OKX position belongs to another trader" if row && row["uniqueCode"] != code
          row
        end
        past = find.call(POSITIONS_PATH)
        return close(past, past["subPosId"]).merge("status" => "closed") if past && past["closeTime"].to_s != ""
        current = find.call(CURRENT_POSITIONS_PATH)
        current && current_position(current, code).merge("status" => "open")
      end

      # One trader's 90-day record, from the public pnl and stats endpoints: cumulative PnL and
      # return as of the latest day, the change of that cumulative return over the last day, and
      # win ratio with profitable and losing days. Read-only, no credentials.
      def trader_summary(unique_code)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        query = { "instType" => "SWAP", "uniqueCode" => unique_code.to_s, "lastDays" => LAST_90_DAYS }
        days = @okx.data(PNL_PATH, query, retry_transient: true).map do |row|
          { "begin_ms" => Integer(field(row, "beginTs", /\A\d{13}\z/), 10), "pnl" => decimal(row, "pnl"), "pnl_ratio" => decimal(row, "pnlRatio") }
        end.sort_by { |day| -day["begin_ms"] }
        stats = @okx.data(STATS_PATH, query, retry_transient: true)
        raise Error, "OKX stats response must hold one row" unless stats.size == 1
        latest, previous = days
        {
          "unique_code" => unique_code.to_s,
          "window_days" => 90,
          "as_of" => latest && Time.at(Rational(latest["begin_ms"], 1000)).utc.iso8601(3),
          "pnl_90d" => latest&.fetch("pnl"),
          "pnl_ratio_90d" => latest&.fetch("pnl_ratio"),
          "pnl_ratio_change_1d" => latest && previous && (BigDecimal(latest["pnl_ratio"]) - BigDecimal(previous["pnl_ratio"])).to_s("F"),
          "win_ratio_90d" => decimal(stats.first, "winRatio"),
          "profit_days_90d" => count(stats.first, "profitDays"),
          "loss_days_90d" => count(stats.first, "lossDays")
        }
      rescue Error => error
        error.stage ||= "trader_summary"
        raise
      end

      # What a person is shown about a trader after following him: the return and the PnL (USDT)
      # over 7, 30 and 90 days, and his latest position (the one opened last) with its result. From
      # the public pnl and history endpoints, no credentials. The history also gives the share of his
      # newest closed positions that ended in profit. With `windows: false` only the history is read, one request. A part OKX cannot give is nil and named in `unavailable`.
      def trader_activity(unique_code, windows: true)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        code = unique_code.to_s
        unavailable = {}
        part = lambda do |name, &read|
          read.call
        rescue OkxPublic::RateLimited
          unavailable[name] = "upstream_rate_limited"
          nil
        rescue OkxPublic::TransientError
          unavailable[name] = "upstream_unavailable"
          nil
        rescue OkxPublic::Error
          unavailable[name] = "upstream_data_error"
          nil
        end
        rows = part.call("history") { history(code) }
        last = rows && part.call("last_position") { last_position(rows) }
        results = rows && part.call("recent_results") { recent_results(rows) }
        ranges = windows ? WINDOWS.to_h { |name, days| [name, part.call("window_#{name}") { window(code, days) }] } : nil
        { "unique_code" => code, "last_position" => last, "recent_results" => results, "windows" => ranges, "unavailable" => unavailable }
      end

      # OKX's own cumulative PnL and return over its last seven days, as of its latest daily value; nil without one.
      def seven_day_return(unique_code)
        raise ArgumentError, "unique_code is invalid" unless UNIQUE_CODE.match?(unique_code.to_s)
        window(unique_code.to_s, WINDOWS.fetch("7d"))
      rescue Error => error
        error.stage ||= "seven_day_return"
        raise
      end

      private

      # Cumulative PnL and return as of the latest day of one OKX window.
      def window(code, days)
        rows = @okx.data(PNL_PATH, { "instType" => "SWAP", "uniqueCode" => code, "lastDays" => days }, retry_transient: true)
        latest = rows.max_by { |row| Integer(field(row, "beginTs", /\A\d{13}\z/), 10) }
        latest && { "pnl" => decimal(latest, "pnl"), "pnl_ratio" => decimal(latest, "pnlRatio"), "as_of" => millis(latest, "beginTs") }
      end

      def history(code)
        @okx.data(POSITIONS_PATH, { "instType" => "SWAP", "uniqueCode" => code, "limit" => HISTORY_ROWS.to_s }, retry_transient: true)
          .select { |row| row["uniqueCode"] == code }
      end

      # The position opened last among the newest history rows. A row without a close time is still
      # open and its result is not final.
      def last_position(rows)
        row = rows.max_by { |item| Integer(field(item, "openTime", /\A\d{13}\z/), 10) }
        return nil unless row
        side = row["posSide"]
        side = BigDecimal(decimal(row, "subPos")).negative? ? "short" : "long" if side == "net"
        raise Error, "OKX posSide is invalid" unless %w[long short].include?(side)
        open = row["closeTime"].to_s.empty?
        { "instrument" => field(row, "instId", INSTRUMENT), "side" => side, "status" => open ? "open" : "closed",
          "opened_at" => millis(row, "openTime"), "closed_at" => open ? nil : millis(row, "closeTime"),
          "pnl_usdt" => decimal(row, "pnl"), "pnl_ratio" => decimal(row, "pnlRatio") }
      end

      # How many of the trader's newest closed positions ended in profit (open ones are not counted).
      def recent_results(rows)
        closed = rows.reject { |row| row["closeTime"].to_s.empty? }
        wins = closed.count { |row| BigDecimal(decimal(row, "pnl")).positive? }
        { "closed" => closed.size, "wins" => wins, "win_rate" => closed.empty? ? nil : (BigDecimal(wins) / closed.size).round(4).to_s("F") }
      end

      def get(path, query)
        @okx.get(path, query)
      end

      def position(row, unique_code)
        raise Error, "OKX position belongs to another trader" unless row["uniqueCode"] == unique_code
        side = row["posSide"]
        quantity = BigDecimal(decimal(row, "subPos"))
        side = quantity.negative? ? "short" : "long" if side == "net"
        raise Error, "OKX posSide is invalid" unless %w[long short].include?(side)
        opened = Integer(field(row, "openTime", /\A\d{13}\z/), 10)
        closed = Integer(field(row, "closeTime", /\A\d{13}\z/), 10)
        raise Error, "OKX position closes before it opens" if closed < opened
        open_price = decimal(row, "openAvgPx")
        close_price = decimal(row, "closeAvgPx")
        raise Error, "OKX position price is not positive" unless BigDecimal(open_price).positive? && BigDecimal(close_price).positive?
        {
          "sub_position_id" => field(row, "subPosId", SUB_POSITION_ID),
          "instrument" => field(row, "instId", INSTRUMENT),
          "side" => side,
          "leverage" => decimal(row, "lever"),
          "open_price" => open_price,
          "close_price" => close_price,
          "opened_at_ms" => opened,
          "closed_at_ms" => closed,
          "opened_at" => Time.at(Rational(opened, 1000)).utc.iso8601(3),
          "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3),
          "leader_pnl_ratio" => decimal(row, "pnlRatio")
        }
      end

      # Every history row with a close time, priced or not: what confirms that a position closed.
      def close(row, id)
        closed = Integer(field(row, "closeTime", /\A\d{13}\z/), 10)
        price = optional_decimal(row, "closeAvgPx")
        raise Error, "OKX position price is not positive" if price && !BigDecimal(price).positive?
        { "sub_position_id" => id, "closed_at_ms" => closed, "closed_at" => Time.at(Rational(closed, 1000)).utc.iso8601(3), "close_price" => price }
      end

      def current_position(row, unique_code)
        raise Error, "OKX position belongs to another trader" unless row["uniqueCode"] == unique_code
        instrument = optional(row, "instId", INSTRUMENT)
        opened = optional(row, "openTime", /\A\d{13}\z/)
        quantity = optional_decimal(row, "subPos")
        side = row["posSide"]
        if side == "net"
          # A net position has no side of its own: the sign of its size says which. A blank or
          # zero size says nothing, and a side is never guessed.
          side = quantity.nil? || BigDecimal(quantity).zero? ? nil : (BigDecimal(quantity).negative? ? "short" : "long")
        else
          raise Error, "OKX posSide is invalid" unless %w[long short].include?(side)
        end
        {
          "sub_position_id" => field(row, "subPosId", SUB_POSITION_ID),
          "hidden" => instrument.nil?,
          "instrument" => instrument,
          "side" => side,
          "leverage" => optional_decimal(row, "lever"),
          "open_price" => optional_decimal(row, "openAvgPx"),
          "size" => quantity && BigDecimal(quantity).abs.to_s("F"),
          "margin" => optional_decimal(row, "margin"),
          "mark_price" => optional_decimal(row, "markPx"),
          "unrealized_pnl" => optional_decimal(row, "upl"),
          "opened_at_ms" => opened && Integer(opened, 10),
          "opened_at" => opened && Time.at(Rational(Integer(opened, 10), 1000)).utc.iso8601(3)
        }
      end

      # A field OKX may leave blank: nil when blank, a loud error when present but malformed.
      def optional(hash, name, pattern)
        value = hash[name]
        return nil if value.nil? || value == ""
        raise Error, "OKX #{name} is invalid" unless value.is_a?(String) && pattern.match?(value)
        value
      end

      def optional_decimal(hash, name)
        value = optional(hash, name, /\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/)
        value && BigDecimal(value).to_s("F")
      end

      def query_for(options)
        raise ArgumentError, "options must be an object" unless options.is_a?(Hash)
        options = options.transform_keys(&:to_s)
        raise ArgumentError, "unknown option" unless (options.keys - OPTIONS).empty?
        query = { "instType" => "SWAP" }
        if options.key?("sort")
          raise ArgumentError, "sort must be one of #{SORT_TYPES.join(', ')}" unless SORT_TYPES.include?(options["sort"].to_s)
          query["sortType"] = options["sort"].to_s
        end
        if options.key?("state")
          raise ArgumentError, "state must be all or vacancy" unless %w[all vacancy].include?(options["state"].to_s)
          query["state"] = options["state"].to_s == "vacancy" ? "1" : "0"
        end
        if options.key?("min_lead_days")
          code = MIN_LEAD_DAYS[integer(options["min_lead_days"], "min_lead_days")]
          raise ArgumentError, "min_lead_days must be one of #{MIN_LEAD_DAYS.keys.join(', ')}" unless code
          query["minLeadDays"] = code
        end
        { "min_assets" => "minAssets", "max_assets" => "maxAssets", "min_aum" => "minAum", "max_aum" => "maxAum" }.each do |key, param|
          query[param] = amount(options[key], key) if options.key?(key)
        end
        [%w[minAssets maxAssets], %w[minAum maxAum]].each do |low, high|
          next unless query.key?(low) && query.key?(high)
          raise ArgumentError, "#{low} must not exceed #{high}" if BigDecimal(query[low]) > BigDecimal(query[high])
        end
        if options.key?("data_version")
          raise ArgumentError, "data_version must be 14 digits" unless /\A\d{14}\z/.match?(options["data_version"].to_s)
          query["dataVer"] = options["data_version"].to_s
        end
        if options.key?("page")
          page = integer(options["page"], "page")
          raise ArgumentError, "page must be positive" unless page.positive?
          query["page"] = page.to_s
        end
        if options.key?("limit")
          limit = integer(options["limit"], "limit")
          raise ArgumentError, "limit must be between 1 and 20" unless (1..20).cover?(limit)
          query["limit"] = limit.to_s
        end
        query
      end

      def normalize(document, query)
        raise Error, "OKX response is not an object" unless document.is_a?(Hash)
        code = document["code"].to_s
        raise RateLimited, "OKX rate limit reached" if code == "50011"
        raise Error, "OKX error #{code}: #{document['msg']}" unless code == "0"
        pages = document["data"]
        raise Error, "OKX response has no data" unless pages.is_a?(Array) && pages.size == 1 && pages.first.is_a?(Hash)
        page = pages.first
        ranks = page["ranks"]
        raise Error, "OKX response has no ranks" unless ranks.is_a?(Array)
        version = field(page, "dataVer", /\A\d{14}\z/)
        # OKX silently serves the latest snapshot for an unknown dataVer; never mix snapshots.
        if query.key?("dataVer") && version != query["dataVer"]
          raise Error, "OKX data version #{query['dataVer']} is no longer available (got #{version})"
        end
        {
          "source" => "okx",
          "endpoint" => PATH,
          "instrument_type" => query["instType"],
          "sort" => query.fetch("sortType", "overview"),
          "data_version" => version,
          "page" => Integer(query.fetch("page", "1")),
          "limit" => Integer(query.fetch("limit", "10")),
          "total_pages" => count(page, "totalPage"),
          "traders" => ranks.map { |rank| trader(rank) }
        }
      end

      # Order is preserved exactly as OKX ranked it; nothing is re-sorted.
      def trader(rank)
        raise Error, "OKX rank is not an object" unless rank.is_a?(Hash)
        copy_traders = count(rank, "copyTraderNum")
        max_copy_traders = count(rank, "maxCopyTraderNum")
        instruments = rank.fetch("traderInsts", [])
        raise Error, "OKX traderInsts is invalid" unless instruments.is_a?(Array) && instruments.all?(String)
        ratios = rank.fetch("pnlRatios", [])
        raise Error, "OKX pnlRatios is invalid" unless ratios.is_a?(Array) && ratios.all?(Hash)
        {
          "unique_code" => field(rank, "uniqueCode", UNIQUE_CODE),
          "nickname" => rank["nickName"].to_s,
          "avatar_url" => AVATAR_URL.match?(rank["portLink"].to_s) ? rank["portLink"] : nil,
          "margin_currency" => field(rank, "ccy", /\A[A-Z0-9]{2,10}\z/),
          "lead_days" => count(rank, "leadDays"),
          "pnl_90d" => decimal(rank, "pnl"),
          "pnl_ratio_90d" => decimal(rank, "pnlRatio"),
          "win_ratio" => decimal(rank, "winRatio"),
          "aum" => decimal(rank, "aum"),
          "copy_traders" => copy_traders,
          "max_copy_traders" => max_copy_traders,
          "accumulated_copy_traders" => count(rank, "accCopyTraderNum"),
          # Raw OKX copyState: "0" non-copy, "1" copy. Not the same fact as vacancy.
          "copy_state" => field(rank, "copyState", /\A[01]\z/),
          # Numerical capacity only (copyTraderNum < maxCopyTraderNum). It does not prove
          # the trader is eligible to be copied; OKX documents no such field here.
          "has_capacity" => copy_traders < max_copy_traders,
          "instruments" => instruments,
          "daily_pnl_ratios" => ratios.map do |ratio|
            { "begin_at" => millis(ratio, "beginTs"), "pnl_ratio" => decimal(ratio, "pnlRatio") }
          end
        }
      end

      def field(hash, name, pattern)
        value = hash[name]
        raise Error, "OKX #{name} is invalid" unless value.is_a?(String) && pattern.match?(value)
        value
      end

      def count(hash, name)
        Integer(field(hash, name, /\A\d{1,12}\z/), 10)
      end

      # OKX sends small values in scientific notation (e.g. daily pnlRatio "-1.0E-4"); the
      # exponent is bounded and the result is normalized to plain decimal notation.
      def decimal(hash, name)
        value = field(hash, name, /\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/)
        BigDecimal(value).to_s("F")
      end

      def millis(hash, name)
        Time.at(Rational(Integer(field(hash, name, /\A\d{13}\z/), 10), 1000)).utc.iso8601(3)
      end

      def integer(value, name)
        Integer(value.to_s, 10)
      rescue ArgumentError
        raise ArgumentError, "#{name} must be an integer"
      end

      def amount(value, name)
        # OKX rejects decimal notation here ("10.0" -> code 51000), so only whole USDT.
        raise ArgumentError, "#{name} must be a whole non-negative USDT amount" unless /\A\d{1,15}\z/.match?(value.to_s)
        Integer(value.to_s, 10).to_s
      end
    end
  end
end
