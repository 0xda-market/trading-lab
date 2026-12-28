# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "json"
require "net/http"
require "time"
require "io/wait"
require "openssl"
require "zlib"

module ZeroXDA
  module TradingLab
    # One scheduled capture. The trusted relay sends only normalized records of one source:
    # `chainlink` settles the market, `okx-proxy` approximates it with the OKX index.
    # STDOUT is reserved for complete replay rows. The audit file includes rejected evidence.
    class QuantCollector
      RULE = "btc-usd-chainlink-60s-up-gte"
      STREAM = "https://data.chain.link/streams/btc-usd-twap-60s-streams"
      CLOB = "https://clob.polymarket.com"
      GAMMA = "https://gamma-api.polymarket.com"
      POLL_MS = 10
      # The last price and each book may take this long. A slower one is not used.
      PATIENCE_MS = 1_000
      # The paper order reaches the market this long after the decision.
      ORDER_MS = 500
      PROVIDERS = { "chainlink" => "chainlink", "okx-proxy" => "okx" }.freeze
      class Gap < StandardError; end
      # A failed or unreadable response. Another request may succeed.
      class Unavailable < Gap; end

      def self.check_start(start)
        raise ArgumentError, "unaligned start" unless start.positive? && (start % 300).zero?
      end

      def initialize(start, audit:, source: "chainlink", now: -> { (Time.now.to_r * 1000).floor },
                     wait: ->(s) { sleep(s) }, http: nil, background: nil)
        self.class.check_start(start)
        @provider = PROVIDERS.fetch(source) { raise ArgumentError, "source must be #{PROVIDERS.keys.join(' or ')}" }
        @source = source
        @start, @audit, @now, @wait = start, audit, now, wait
        # http returns the raw body. background starts a request and returns a poll
        # that gives nil while it runs, then [body or error, completion time in ms].
        @http = http || method(:request)
        @background = background || method(:in_thread)
        @slug = "btc-updown-5m-#{start}"
        @base = start * 1000
        @ticks = []
        @last = 0
      end

      def capture(input)
        raise Gap, "start collector before opening" if clock >= @base
        until_ms(@base - 10_000)
        market = metadata
        info = fetch("#{CLOB}/clob-markets/#{@condition}")
        configure(info)
        raise Gap, "market not active" unless market["active"] == true && market["closed"] == false
        raise Gap, "late discovery" if clock >= @base
        deadline = @base + 247_000 + PATIENCE_MS
        read_feed(input, deadline)
        raise Gap, "missing opening TWAP" unless @opening
        raise Gap, "incomplete spot series" unless @ticks.size == 61
        raise Gap, "flat minute" if @ticks.map { |t| t.last.to_f }.uniq.size == 1
        # A decision after the deadline cannot be backdated, so there is none. The window is kept
        # without a trade, as when the book is late.
        decided = clock
        if decided > deadline
          log("book_gap", "late decision") if @decision
          @decision = nil
          decided = deadline
        end
        execution = snapshot(decided + ORDER_MS)
        read_feed(input, @base + 310_000, closing: true)
        raise Gap, "missing closing TWAP" unless @closing
        resolved, outcome = confirm(market)
        opening, closing = [@opening, @closing].map { |v| rounded(v) }
        raise Gap, "invalid TWAP" unless [opening, closing].all? { |v| BigDecimal(v).positive? }
        if (BigDecimal(opening) <=> BigDecimal(closing)) != (BigDecimal(@opening) <=> BigDecimal(@closing))
          raise Gap, "TWAP comparison would lose precision"
        end
        row = { "rule" => RULE, "start" => @start, "opening_twap" => opening,
                "closing_twap" => closing, "resolved_ms" => resolved, "ticks" => @ticks,
                "decision_ms" => decided, "decision" => @decision, "execution" => execution,
                "min_shares" => @minimum, "fee_rate" => @fee }
        # Proxy averages cannot decide the market, so the row carries the official outcome.
        row = row.merge("source" => @source, "outcome" => outcome) if proxy?
        log("accepted", row)
        row
      rescue Gap, KeyError, TypeError, ArgumentError, JSON::ParserError, NoMethodError => e
        reason = e.is_a?(Gap) ? e.message : "invalid evidence (#{e.class})"
        log("rejected", reason)
        raise Gap, reason
      end

      private

      def proxy?
        @source != "chainlink"
      end

      def clock
        current = @now.call
        raise Gap, "clock moved backwards" if current < @last
        @last = current
      end

      def until_ms(target)
        delay = target - clock
        @wait.call(delay / 1000.0) if delay.positive?
      end

      def log(kind, data)
        @audit.puts JSON.generate(start: @start, ms: @last, kind: kind, data: data)
        @audit.flush
      end

      def request(url, body)
        uri = URI(url)
        req = body ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
        req["Content-Type"] = "application/json"
        req.body = JSON.generate(body) if body
        response = Net::HTTP.start(uri.host, 443, use_ssl: true, open_timeout: 2, read_timeout: 3,
                                   write_timeout: 2, max_retries: 0) { |h| h.request(req) }
        raise Unavailable, "HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
        body = response.body.to_s.dup.force_encoding(Encoding::UTF_8)
        raise Unavailable, "invalid response encoding" unless body.valid_encoding?
        body
      rescue IOError, SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError,
             Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error => e
        raise Unavailable, "transport #{e.class}"
      end

      def fetch(url, body = nil)
        raw = @http.call(url, body)
        clock
        parse(url, raw)
      end

      # The audit keeps the exact body, so numbers stay as the provider sent them.
      def parse(url, raw)
        log(url, raw)
        JSON.parse(raw, decimal_class: BigDecimal)
      rescue JSON::ParserError
        raise Unavailable, "response is not JSON"
      end

      def in_thread(url, body)
        thread = Thread.new do
          result = begin
            @http.call(url, body)
          rescue Gap => e
            e
          end
          [result, @now.call]
        end
        thread.report_on_exception = false
        -> { thread.value unless thread.alive? }
      end

      def metadata
        # Gamma's CDN caches each URL for five minutes, longer than settlement takes.
        m = fetch("#{GAMMA}/markets/slug/#{@slug}?_=#{clock}")
        description = m.fetch("description")
        id = m.fetch("conditionId")
        raise Gap, "unexpected market" unless m.fetch("slug") == @slug &&
          Time.iso8601(m.fetch("endDate")).to_r == @start + 300 &&
          id.match?(/\A0x[0-9a-fA-F]{64}\z/) &&
          m.fetch("resolutionSource").delete_suffix("/") == STREAM &&
          description.include?("60-second") && description.include?("TWAP") &&
          description.include?('resolve to "Up"') && description.include?("greater than or equal to") &&
          description.include?("at the beginning") && description.include?("at the end")
        raise Gap, "market changed" if @condition && @condition != id
        @condition = id
        m
      end

      def rounded(value)
        BigDecimal(value).round(12, BigDecimal::ROUND_HALF_UP).to_s("F")
      end

      def decimal(value, oracle: false)
        s = value.is_a?(BigDecimal) ? value.to_s("F") : value.to_s
        raise Gap, "bad decimal" unless /\A\d{1,12}(?:\.\d{1,18})?\z/.match?(s) && BigDecimal(s).positive?
        raise Gap, "unsupported book precision" unless oracle || BigDecimal(s) == BigDecimal(rounded(s))
        BigDecimal(s).to_s("F")
      end

      def configure(info)
        tokens = info.fetch("t")
        @ids = tokens.to_h { |t| [t.fetch("o").downcase, t.fetch("t")] }
        raise Gap, "invalid tokens" unless tokens.size == 2 && @ids.keys.sort == %w[down up] &&
          @ids.values.uniq.size == 2 && @ids.values.all? { |id| id.match?(/\A\d{1,80}\z/) }
        @minimum = decimal(info.fetch("mos"))
        fd = info.fetch("fd")
        @fee = decimal(fd.fetch("r"))
        raise Gap, "unsupported fee or size" unless fd.fetch("e") == 1 && BigDecimal(@fee) < 1 &&
          BigDecimal(@minimum) <= 5
      end

      def books_request
        ["#{CLOB}/books", @ids.values.map { |id| { "token_id" => id } }]
      end

      def snapshot(target)
        until_ms(target)
        guard_book do
          raise Gap, "missed capture interval" unless clock.between?(target, target + PATIENCE_MS)
          url, body = books_request
          raw = @http.call(url, body)
          read_books(raw, clock, target)
        end
      end

      def guard_book
        yield
      rescue Gap, KeyError, ArgumentError, TypeError, NoMethodError => e
        log("book_gap", e.message)
        nil
      end

      def read_books(raw, captured, target)
        books = parse("#{CLOB}/books", raw)
        raise Gap, "late book" if captured > target + PATIENCE_MS
        raise Gap, "wrong books" unless books.size == 2 &&
          books.map { |book| book.fetch("asset_id") }.sort == @ids.values.sort
        sources = []
        sides = @ids.transform_values do |id|
          book = books.find { |b| b["asset_id"] == id }
          raise Gap, "wrong condition" unless book.fetch("market") == @condition
          source = Integer(book.fetch("timestamp").to_s, 10)
          raise Gap, "stale book" unless (captured - source).between?(0, 2000)
          sources << source
          asks = book.fetch("asks").map { |q| [decimal(q.fetch("price")), decimal(q.fetch("size"))] }
          best = asks.min_by { |q| BigDecimal(q.first) }
          best if best && BigDecimal(best.first) < 1
        end
        sides.merge("ms" => captured, "source_ms" => sources.min)
      end

      # The decision book is requested in the background, because the last ticks
      # arrive at the same time and must be stamped when they are received.
      def poll_decision(current, final: false)
        target = @base + 247_000
        if !@attempted && current >= target
          @attempted = true
          guard_book do
            raise Gap, "missed capture interval" if current > target + PATIENCE_MS
            @pending = @background.call(*books_request)
          end
        elsif @pending
          result = @pending.call
          return unless result || final
          @pending = nil
          @decision = guard_book do
            raise Gap, "late book" unless result
            raw, captured = result
            raise raw if raw.is_a?(Exception)
            read_books(raw, captured, target)
          end
        end
      end

      def read_feed(input, deadline, closing: false)
        buffer = (@buffer ||= +"")
        loop do
          current = clock
          poll_decision(current) unless closing
          break if current > deadline || (closing ? @closing : ready?)
          wake = closing || @attempted ? deadline : @base + 247_000
          wake = [wake, current + POLL_MS].min if @pending
          if (line = buffer.slice!(/\A[^\n]*\n/))
            observe(JSON.parse(line), current)
          elsif current == deadline
            # Complete buffered records are valid at the cutoff; do not wait for more.
            break
          elsif input.wait_readable((wake - current) / 1000.0)
            chunk = input.read_nonblock(8192, exception: false)
            raise Gap, "relay disconnected" if chunk.nil?
            buffer << chunk unless chunk == :wait_readable
            raise Gap, "oversized feed record" if buffer.bytesize > 65_536
          end
        end
        poll_decision(@last, final: true) unless closing
      end

      # The last price is in, and so is the decision book, unless its request failed.
      def ready?
        @ticks.size == 61 && @attempted && !@pending
      end

      def observe(event, received)
        raise Gap, "wrong feed" unless event.fetch("provider") == @provider && event.fetch("symbol") == "btcusd"
        ms = event.fetch("timestamp")
        raise Gap, "invalid source time" unless ms.is_a?(Integer) && ms <= received && (ms % 1000).zero?
        raise Gap, "expected a decimal string" unless event.fetch("value").is_a?(String)
        price = decimal(event.fetch("value"), oracle: true)
        log(proxy? ? "proxy" : "oracle", event.slice("provider", "symbol", "channel", "timestamp", "window_seconds", "value"))
        case event.fetch("channel")
        when "price.crypto.twap"
          raise Gap, "wrong averaging period" unless event.fetch("window_seconds") == 60
          if ms == @base
            raise Gap, "duplicate opening" if @opening
            @opening = price
          elsif ms == @base + 300_000
            @closing = price
          end
        when "price.crypto"
          return unless (ms - @base).between?(187_000, 247_000)
          raise Gap, "missing or reordered tick" unless ms == @base + 187_000 + @ticks.size * 1000
          raise Gap, "invalid BTC price" unless BigDecimal(rounded(price)).positive?
          raise Gap, "late tick" if received > @base + 247_000 + PATIENCE_MS
          @ticks << [ms / 1000, received, rounded(price)]
        else
          raise Gap, "unsupported channel"
        end
      end

      def confirm(initial)
        raise Gap, "already closed" unless initial.fetch("closed") == false
        deadline = @base + 535_000
        while clock < deadline
          market = begin
            metadata
          rescue Unavailable => e
            clock
            log("settlement_retry", e.message)
            nil
          end
          if market && market.fetch("closed") && market["resolutionStatus"] == "resolved"
            outcomes = JSON.parse(market.fetch("outcomes"))
            prices = JSON.parse(market.fetch("outcomePrices"))
            raise Gap, "inconsistent settlement" unless outcomes.sort == %w[Down Up] &&
              prices.sort == %w[0 1] && @last <= deadline
            winner = outcomes[prices.index("1")]
            observed = BigDecimal(@closing) >= BigDecimal(@opening) ? "Up" : "Down"
            raise Gap, "inconsistent settlement" unless proxy? || winner == observed
            return [@last, winner.downcase]
          end
          @wait.call(10)
        end
        raise Gap, "unconfirmed settlement"
      end
    end
  end
end
