# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "json"
require "rbconfig"
require_relative "okx_index_relay"
require_relative "web_socket_client"

module ZeroXDA
  module TradingLab
    # Runs a bounded series of windows. Each window owns one socket, one collect-quant
    # child process and one directory. Windows overlap while earlier ones wait for settlement.
    class QuantCapture
      SOURCE = "okx-proxy"
      # Connect this long before the opening, ahead of the first averaged second.
      LEAD = 80
      # collect-quant gives up on settlement 535 seconds after the opening.
      SETTLED = 550
      # Time for a collector to notice a closed feed and record its rejection.
      DRAIN = 30
      COMMAND = [RbConfig.ruby, File.expand_path("../../../bin/trading-lab", __dir__), "collect-quant"].freeze

      def initialize(root, command: COMMAND, connect: -> { WebSocketClient.new(OkxIndexRelay::URL, open_timeout: 5).connect },
                     log: ->(line) { $stdout.puts(line); $stdout.flush }, now: -> { Time.now.to_f }, wait: ->(s) { sleep(s) })
        raise ArgumentError, "capture directory must exist and be private (0700)" unless File.directory?(root) && (File.stat(root).mode & 0o077).zero?
        @root, @command, @connect, @log, @now, @wait = root, command, connect, log, now, wait
      end

      # Returns the number of windows that did not produce a row.
      def run(count)
        raise ArgumentError, "windows must be positive" unless count.positive?
        start = ((@now.call + LEAD) / 300.0).ceil * 300
        windows = Array.new(count) do |index|
          opening = start + index * 300
          delay = opening - LEAD - @now.call
          @wait.call(delay) if delay.positive?
          Thread.new { window(opening).tap { |status| @log.call("#{opening} #{status}") } }
        end
        windows.map(&:value).count { |status| status != "accepted" }
      end

      def window(start)
        return "missed" if @now.call >= OkxIndexRelay.first_second(start)
        folder = File.join(@root, start.to_s)
        begin
          Dir.mkdir(folder, 0o700)
        rescue Errno::EEXIST
          return "exists"
        end
        reason = collect(start, folder)
        return "accepted" unless reason
        File.write(File.join(folder, "rejected"), "#{reason}\n", perm: 0o600)
        "rejected: #{reason}"
      rescue StandardError => error
        "failed: #{error.class}"
      end

      private

      # Nil on success, otherwise the reason. The feed's own failure explains more than
      # the disconnect the collector sees, and the collector's more than a broken pipe.
      def collect(start, folder)
        partial, errors = %w[partial stderr.log].map { |name| File.join(folder, name) }
        reader, writer = IO.pipe
        child = Process.detach(Process.spawn(*@command, start.to_s, File.join(folder, "audit.jsonl"), SOURCE,
                                             in: reader, out: [partial, "wx", 0o600], err: [errors, "wx", 0o600]))
        reader.close
        failure = feed(start, writer)
        writer.close
        limit = failure ? [@now.call, start].max + DRAIN : start + SETTLED
        return failure || "collector timed out" unless child.join([limit - @now.call, 0].max)
        return failure if failure
        return File.readlines(errors, chomp: true).last || "collector stopped" unless child.value.success?
        lines = File.readlines(partial)
        return "unexpected collector output" unless lines.size == 1 && JSON.parse(lines.first)["start"] == start
        File.rename(partial, File.join(folder, "row.jsonl"))
        nil
      ensure
        writer&.close
        if child&.alive?
          Process.kill(:KILL, child.pid)
          child.join
        end
      end

      def feed(start, writer)
        socket = @connect.call
        OkxIndexRelay.new(start, socket: socket, output: writer, now: -> { (@now.call * 1000).floor }).run
        nil
      rescue Errno::EPIPE
        nil
      rescue OkxIndexRelay::Gap, WebSocketClient::Error => error
        error.message
      ensure
        socket&.close
      end
    end
  end
end
