# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "minitest/autorun"
require "socket"
require "pug"

module Pug
  module TestSupport
    # Stands in for sdk-node's console spies: the never-raises contract is asserted through
    # what was logged.
    class LogCapture
      def initialize
        @entries = []
        @lock = Mutex.new
      end

      def info(message)
        @lock.synchronize { @entries << [:info, message] }
      end

      def warn(message)
        @lock.synchronize { @entries << [:warn, message] }
      end

      def error(message)
        @lock.synchronize { @entries << [:error, message] }
      end

      def infos
        @lock.synchronize { @entries.filter_map { |level, message| message if level == :info } }
      end

      def warnings
        @lock.synchronize { @entries.filter_map { |level, message| message if level == :warn } }
      end

      def errors
        @lock.synchronize { @entries.filter_map { |level, message| message if level == :error } }
      end

      def clear
        @lock.synchronize { @entries.clear }
      end
    end

    # check answers CheckCompatibility, apart from the calls the handler sees and recorded lists:
    # a ScriptedCheck, or its outcomes. By default it serves every package the client calls.
    class FakeRPC
      attr_reader :check

      def initialize(check: nil, &handler)
        @handler = handler || ->(_name, _request) {}
        @check = check.is_a?(ScriptedCheck) ? check : ScriptedCheck.new(check || TestSupport.compatible)
        @calls = Queue.new
        @timeouts = Queue.new
      end

      # The real client always returns a response, so a handler returning nil gets an empty one.
      def unary(name, request, timeout: nil)
        return @check.call(request) if name == :check_compatibility

        @calls << [name, request]
        @timeouts << timeout
        @handler.call(name, request) || RPC::PROCEDURES.fetch(name)[2].new
      end

      def recorded
        Array.new(@calls.size) { @calls.pop }
      end

      # The timeout each recorded call was given, in order.
      def timeouts
        Array.new(@timeouts.size) { @timeouts.pop }
      end
    end

    # A minimal HTTP/1.1 server for driving the SDK over a real socket. The handler gets each
    # request and returns [status, headers, body]; a body Array is sent chunked, one element per
    # chunk, and a Proc element runs between chunks (to stall a stream, say). Given check, a
    # CheckCompatibilityResponse, the server answers CheckCompatibility with it itself, and keeps
    # those requests apart, in checks.
    class FakeServer
      Request = Struct.new(:verb, :path, :headers, :body)
      CHECK_PATH = "/public.protocol.v1.ProtocolService/CheckCompatibility"

      attr_reader :url

      def initialize(check: nil, &handler)
        @handler = handler
        @check = check
        @server = TCPServer.new("127.0.0.1", 0)
        @url = "http://127.0.0.1:#{@server.addr[1]}"
        @requests = Queue.new
        @checks = Queue.new
        @connections = []
        @accept = Thread.new do
          loop do
            socket = @server.accept
            @connections << Thread.new(socket) { |conn| serve(conn) }
          end
        rescue IOError, Errno::EBADF
          nil
        end
      end

      def requests
        Array.new(@requests.size) { @requests.pop }
      end

      def checks
        Array.new(@checks.size) { @checks.pop }
      end

      def next_request(timeout: 5)
        @requests.pop(timeout: timeout)
      end

      def close
        @server.close
        @accept.join
        @connections.each(&:kill)
      end

      private

      def serve(socket)
        while (line = socket.gets)
          verb, path, = line.split
          headers = {}
          while (header = socket.gets) && header != "\r\n"
            name, value = header.split(":", 2)
            headers[name.downcase] = value.strip
          end
          request = Request.new(verb, path, headers, socket.read(headers.fetch("content-length", "0").to_i))
          if @check && path.end_with?(CHECK_PATH)
            @checks << request
            next respond(socket, 200, { "Content-Type" => "application/proto" }, @check.class.encode(@check))
          end

          @requests << request
          respond(socket, *@handler.call(request))
        end
      rescue IOError, SystemCallError
        nil
      ensure
        socket.close
      end

      def respond(socket, status, headers, body)
        socket.write("HTTP/1.1 #{status} X\r\n")
        headers.each { |name, value| socket.write("#{name}: #{value}\r\n") }
        if body.is_a?(Array)
          socket.write("Transfer-Encoding: chunked\r\n\r\n")
          body.each do |chunk|
            next chunk.call if chunk.is_a?(Proc)

            socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
          end
          socket.write("0\r\n\r\n")
        else
          socket.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
        end
      end
    end

    # Stands in for the CheckCompatibility call. Each call takes the next outcome, and the last
    # one repeats: a response, an exception to raise, or a Proc to run on the gate's thread, to
    # block or to answer late. The thread each call ran on can be joined, which waits for the
    # gate to have taken in its result.
    class ScriptedCheck
      def initialize(*outcomes)
        @outcomes = outcomes
        @requests = []
        @threads = []
        @lock = Mutex.new
      end

      def call(request)
        outcome = @lock.synchronize do
          @requests << request
          @threads << Thread.current
          @outcomes.size > 1 ? @outcomes.shift : @outcomes.first
        end
        outcome = outcome.call if outcome.is_a?(Proc)
        raise outcome if outcome.is_a?(Exception)

        outcome
      end

      def requests = @lock.synchronize { @requests.dup }

      def calls = @lock.synchronize { @requests.size }

      def last_thread = @lock.synchronize { @threads.last }
    end

    # rand at a fixed point, so a jittered delay is exact: 0.5 leaves it as is.
    FixedRandom = Struct.new(:value) do
      def rand = value
    end

    # Short enough for a test to wait out, on real time.
    SHORT = Pug::Gate::Intervals.new(first_backoff: 0.05, max_backoff: 0.4, recheck: 0.2, refresh: 3600)

    # A CheckCompatibility answer serving every package the client calls at its minor, but for
    # the minors given.
    def self.compatible(minors = {})
      v1 = Pug::Proto::Public::Protocol::V1
      packages = Pug::Proto::REQUIRED_MINORS.merge(minors).map do |name, minor|
        v1::Package.new(name: name, minor: minor, status: :PACKAGE_STATUS_SERVED)
      end
      v1::CheckCompatibilityResponse.new(packages: packages, server_version: "v0.0.81")
    end

    def compatible(minors = {}) = TestSupport.compatible(minors)

    # A real gate whose calls go to a ScriptedCheck of the outcomes, kept in @check.
    def scripted_gate(*outcomes, intervals: SHORT)
      @check = ScriptedCheck.new(*outcomes)
      Pug::Gate.new(call: @check.method(:call), sdk: "sdk-ruby", version: Pug::VERSION,
                    required_minors: Pug::Proto::REQUIRED_MINORS, timeout: 5, log: Pug::Log.new(logs),
                    intervals: intervals, random: FixedRandom.new(0.5))
    end

    # An events queue's view of a gate on a server that serves every package, for queue tests
    # about something else.
    def serving_view(noun = Pug::Batcher::EVENTS, limit = Pug::Batcher::DEFAULTS[:max_queue_size])
      scripted_gate(compatible).queue("sdk.events.v1", noun, limit)
    end

    UUID = "0199d0c1-6a3e-7e8e-9f00-000000000000"

    def logs
      @logs ||= LogCapture.new
    end

    def wait_until(timeout: 5)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until yield
        flunk "timed out waiting for condition" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end

    def envelope(flags, data)
      [flags, data.bytesize].pack("CN") + data
    end
  end
end
