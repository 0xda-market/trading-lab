# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "json"
require_relative "quant_replay"
require_relative "quant_report"
require_relative "research_store"

module ZeroXDA
  module TradingLab
    # Scores each window that capture-quant finished, once, in the background, and keeps the
    # result. It only reads the capture's directory, which may be a read-only mount.
    class QuantScores
      # The mount point of the capture's volume in the production image.
      DIRECTORY = "/var/lib/quant"
      INTERVAL = 30
      # A replay is pure computation. The pause leaves the service time to answer while a week is caught up.
      PAUSE = 0.5
      MAX_REASON = 200
      TABLE = "#{ResearchStore::SCHEMA}.quant_windows"

      def initialize(store, root: DIRECTORY, wait: ->(s) { sleep(s) }, logger: $stderr, monotonic: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @store, @root, @wait, @logger = store, root, wait, logger
        @refused = {}
        @monotonic = monotonic
        @scan = nil
      end

      def start
        Thread.new do
          Thread.current.priority = -1
          loop do
            tick
            @wait.call(INTERVAL)
          end
        end
        self
      end

      # False until everything the capture had finished is scored. A gap means nothing before that.
      def complete?
        !scan_token.nil?
      end

      # A scan only covers files present at its start. Allow two missed polling intervals.
      def scan_token
        snapshot = @scan
        snapshot if snapshot && @monotonic.call - snapshot.first < 3 * INTERVAL
      end

      def tick
        @scan = nil
        started = @monotonic.call
        scan
        @scan = [started, Object.new].freeze
      rescue StandardError => error
        log("scan", error.class.name)
      end

      # Every scored window, oldest first: [start, result or nil, reason or nil].
      def windows
        @store.with do |db|
          db.exec("SELECT start, result, reason FROM #{TABLE} ORDER BY start").map do |row|
            [Integer(row["start"], 10), row["result"] && JSON.parse(row["result"]), row["reason"]]
          end
        end
      end

      private

      def scan
        known = @store.with { |db| db.exec("SELECT start FROM #{TABLE}").column_values(0) }
        (Dir.children(@root).grep(/\A[1-9]\d{0,17}\z/) - known - @refused.keys).sort_by(&:to_i).each { |name| score(name) }
      end

      def score(name)
        row, rejected = %w[row.jsonl rejected].map { |file| File.join(@root, name, file) }
        if File.file?(row)
          save(name, JSON.generate(judge(JSON.parse(File.read(row)), name)), nil)
          @wait.call(PAUSE)
        elsif File.file?(rejected)
          text = File.read(rejected)
          # The capture ends the reason with a newline. Without it the file is still being written.
          save(name, nil, QuantReport.reason(text)[0, MAX_REASON]) if text.end_with?("\n") && !text.strip.empty?
        end
      rescue ArgumentError, KeyError, TypeError, NoMethodError, JSON::ParserError => error
        # Not stored: a later release may be able to read it. Until then it counts as absent.
        @refused[name] = true
        log(name, error.message[0, MAX_REASON])
      end

      # The window alone on a full account. QuantBoard applies the running balance.
      def judge(row, name)
        replay = QuantReplay.call([row])
        window = replay.fetch("windows").first
        raise ArgumentError, "window belongs to another directory" unless window["start"].to_s == name
        window.slice("outcome", "models").merge("mismatch" => replay["proxy_mismatches"].positive?)
      end

      def save(name, result, reason)
        @store.with do |db|
          db.exec_params("INSERT INTO #{TABLE} (start, result, reason) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING", [name, result, reason])
        end
      end

      def log(subject, kind)
        @logger&.puts(JSON.generate(error_id: "market.trading.quant_scores.failed", subject: subject, failure_kind: kind))
      end
    end
  end
end
