# frozen_string_literal: true

require_relative "errors"
require_relative "log"
require_relative "proto"

module Pug
  # Asks the server's CheckCompatibility which protocol packages it serves, and at which minor,
  # and decides from the latest answer whether an operation on a package runs. Concurrent callers
  # share one call, made on a thread of its own and bounded by the client's timeout, so a caller
  # that stops waiting never cancels it for the others. The gate runs no timers: a held queue's
  # retry timer is what asks again, and the next operation refreshes an answer that is due, in
  # the background.
  class Gate
    PROTOCOL = Proto::Public::Protocol::V1
    COMPAT_URL = "https://compat.pugs.dev/#"

    # When the gate asks: after a failure, from first_backoff doubling to max_backoff; about a
    # hold, recheck after its answer; about an answer that runs, refresh after it. All but the
    # refresh are spread by a fifth either way.
    Intervals = Data.define(:first_backoff, :max_backoff, :recheck, :refresh)
    INTERVALS = Intervals.new(first_backoff: 5, max_backoff: 300, recheck: 300, refresh: 3600)

    # Each deprecation warning logged so far: each is logged once per process.
    @warned = Set.new
    @warned_lock = Mutex.new

    def self.first_warning?(text)
      @warned_lock.synchronize { !@warned.add?(text).nil? }
    end

    # Why a package's operations can't run against this server, and the lines that say so.
    # reason is :behind, :missing, :no_check, :removed, :disabled or :unknown.
    Hold = Data.define(:package, :reason, :served, :needed, :sdk, :version) do
      def error = IncompatibleError.new("#{facts}. #{link}", code: :unimplemented)

      # The line a queue logs while the hold keeps its items, limit being the queue's cap.
      def holding(noun, limit)
        kept = " They are kept (up to #{limit}) and sent once the server is upgraded." if server_upgrade?
        "holding #{noun.many}: #{facts}.#{kept} #{link}"
      end

      private

      # Upgrading the server ends these. The others need a newer SDK, or the server's own
      # configuration.
      def server_upgrade? = %i[behind missing no_check].include?(reason)

      def link = COMPAT_URL + (server_upgrade? ? sdk : package)

      def facts
        release = "#{sdk} #{version}"
        case reason
        when :behind then "this server serves #{package} minor #{served}, and #{release} needs minor #{needed} or later"
        when :missing then "this server doesn't serve #{package} yet, and #{release} needs minor #{needed} or later"
        when :no_check then "this server doesn't answer CheckCompatibility, so it is older than #{release} supports"
        when :removed then "this server no longer serves #{package}; upgrade #{sdk} past #{version}"
        when :disabled then "this server has #{package} turned off"
        else "this server marks #{package} with a status #{release} doesn't know; upgrade #{sdk}"
        end
      end
    end

    # One answer: no_check when CheckCompatibility itself was answered unimplemented, else each
    # package's first entry by name.
    Answer = Data.define(:no_check, :packages)

    # One call. failure, and number, its count among failures, are set if it lands as one.
    Flight = Struct.new(:done, :failure, :number)

    # The decision on one package for one caller. refusal: nil when the package runs, a Hold, or
    # the call's Pug::Error; delay: the seconds until the gate asks again; served: the package's
    # minor when it runs; deprecation: a warning to log once per process; failed: refusal is a
    # failure no queue has warned about yet.
    Verdict = Data.define(:refusal, :delay, :served, :deprecation, :failed) do
      def initialize(refusal: nil, delay: nil, served: nil, deprecation: nil, failed: false) = super
    end

    # call takes a CheckCompatibilityRequest and returns the response, raising Pug::Error on
    # failure. The clock is what decisions run on; waits are real.
    def initialize(call:, sdk:, version:, required_minors:, timeout:, log:, intervals: INTERVALS,
                   random: Random.new, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @call = call
      @request = PROTOCOL::CheckCompatibilityRequest.new(
        sdk: sdk, sdk_version: version, required_minors: required_minors
      )
      @sdk = sdk
      @version = version
      @minors = required_minors.dup.freeze
      @timeout = timeout
      @log = log
      @intervals = intervals
      @random = random
      @clock = clock
      @lock = Mutex.new
      @landed = ConditionVariable.new
      @answer = nil
      @answer_at = nil
      @recheck_delay = nil # the answer's hold re-check, spread once per answer
      @last_failure = nil
      @failures = 0 # failures so far, numbering each
      @warned_failure = 0 # the last failure a queue warned about
      @retry_at = nil # when the failure backoff ends; nil after an answer
      @backoff = intervals.first_backoff # the next failure's, before the spread
      @flight = nil
      @prefetched = false
      @pid = Process.pid
    end

    # Makes the first call in the background, once, so the first send finds an answer. Once it
    # has run, it reads its flag without the lock, so a track or identify takes only its queue's.
    def prefetch
      return if @prefetched

      @lock.synchronize do
        after_fork
        next if @prefetched

        @prefetched = true
        start if @answer.nil? && !backing_off?
      end
      nil
    end

    # Decides whether a read of package runs, waiting timeout seconds at most (the client's when
    # nil), and returns what is left of them for the read's own call. Raises IncompatibleError
    # while the package holds, or the call's Pug::Error while no answer is known: with none, it
    # asks and waits, failure backoff or not.
    def check(package, timeout: nil)
      deadline = monotonic + (timeout || @timeout)
      refusal = decide(package, :read, deadline).refusal
      raise refusal.error if refusal.is_a?(Hold)
      # Each read gets its own copy of a failure the gate shares.
      raise refusal.dup if refusal

      left = deadline - monotonic
      raise timed_out unless left.positive?

      left
    end

    # A queue's view of the gate. noun and limit, the queue's cap, word its lines.
    def queue(package, noun, limit) = QueueView.new(self, @log, package, noun, limit)

    # The verdict on package for who (:read, :send, :recheck or :final), asking first when who
    # must and waiting for the call until deadline, one timeout away at most. Its warnings are
    # logged outside the lock.
    def decide(package, who, deadline)
      deadline = [deadline, monotonic + @timeout].compact.min
      verdict = @lock.synchronize do
        after_fork
        flight = must_ask(package, who)
        wait(flight, deadline) if flight
        if flight.nil? || flight.done
          verdict_on(package, who, flight)
        else
          Verdict.new(refusal: timed_out, delay: jitter(@intervals.first_backoff))
        end
      end
      note(verdict)
      verdict
    end

    # The default would list the answer and the request.
    def inspect = "#<#{self.class.name}>"

    private

    # Called under the lock. The call who must wait for, or nil to decide on what is known. A
    # running answer that is due is refreshed in the background instead.
    def must_ask(package, who)
      # A send was answered unimplemented, which contradicts the answer it went on.
      return start if who == :recheck

      if @answer.nil?
        # Only a queue's send waits out a failure backoff.
        return if who == :send && backing_off?

        return start
      end
      return if who == :final

      hold, = judge(package)
      return if now < next_ask(hold)
      return start if hold

      start
      nil
    end

    # Called under the lock, which the wait releases.
    def wait(flight, deadline)
      until flight.done
        left = deadline - monotonic
        break unless left.positive?

        @landed.wait(@lock, left)
      end
    end

    # Called under the lock, once the call who waited for, if any, has landed.
    def verdict_on(package, who, flight)
      # A failed re-ask decides nothing, and with no answer a failure stops everything.
      return failed(flight.failure, flight.number, who) if flight&.failure && (who == :recheck || @answer.nil?)
      return failed(@last_failure, @failures, who) if @answer.nil?

      hold, served, deprecation = judge(package)
      return Verdict.new(refusal: hold, delay: [next_ask(hold) - now, 0].max) if hold

      Verdict.new(served: served, deprecation: deprecation)
    end

    # Called under the lock. A queue warns about each failure once.
    def failed(failure, number, who)
      warn = %i[send recheck].include?(who) && number > @warned_failure
      @warned_failure = number if warn
      Verdict.new(refusal: failure, delay: @retry_at ? [@retry_at - now, 0].max : 0, failed: warn)
    end

    # Called under the lock, with an answer. A hold on package; or nil, the minor it runs at and any
    # deprecation to warn about. A package listed twice is judged on its first entry.
    def judge(package)
      return [hold(package, :no_check)] if @answer.no_check

      entry = @answer.packages[package]
      return [hold(package, :missing)] unless entry

      case entry.status
      when :PACKAGE_STATUS_SERVED, :PACKAGE_STATUS_DEPRECATED
        return [hold(package, :behind, entry.minor)] if entry.minor < @minors.fetch(package)

        [nil, entry.minor, (deprecation(package, entry.sunset_date) if entry.status == :PACKAGE_STATUS_DEPRECATED)]
      when :PACKAGE_STATUS_DISABLED then [hold(package, :disabled)]
      when :PACKAGE_STATUS_REMOVED then [hold(package, :removed)]
      # PACKAGE_STATUS_UNSPECIFIED, or a status this release doesn't know, which decodes as an Integer
      else [hold(package, :unknown)]
      end
    end

    def hold(package, reason, served = nil)
      Hold.new(package: package, reason: reason, served: served, needed: @minors.fetch(package), sdk: @sdk,
               version: @version)
    end

    # A sunset date is the first day a pug release may stop serving the package.
    def deprecation(package, sunset_date)
      link = COMPAT_URL + package
      return "this server has deprecated #{package}; upgrade #{@sdk}. #{link}" if sunset_date.empty?

      "pug releases from #{sunset_date} may stop serving #{package}; upgrade #{@sdk}. #{link}"
    end

    # Called under the lock, with an answer. When it is asked about next: the hold's re-check or
    # the refresh, or the end of the failure backoff once a re-check or refresh failed.
    def next_ask(hold)
      at = @answer_at + (hold ? @recheck_delay : @intervals.refresh)
      @retry_at && @retry_at > at ? @retry_at : at
    end

    # Logs a verdict's warnings: a deprecation once per process, a failure once.
    def note(verdict)
      @log.warn(verdict.deprecation) if verdict.deprecation && Gate.first_warning?(verdict.deprecation)
      @log.warn("CheckCompatibility failed, will retry: #{Log.describe(verdict.refusal)}") if verdict.failed
    end

    # Called under the lock. The call in flight, starting one when there is none.
    def start
      return @flight if @flight

      flight = Flight.new(false)
      thread = Thread.new { run(flight) }
      thread.name = "pug-compatibility"
      thread.report_on_exception = false
      @flight = flight
    end

    # Makes the call and lands its result. Whatever it raises, a bug's error included, lands as a
    # failure: its waiters must wake.
    def run(flight)
      result = begin
        @call.call(@request)
      rescue Exception => e # rubocop:disable Lint/RescueException
        e
      end
    ensure
      land(flight, result)
    end

    # Records a call's result, then wakes whoever waits for it.
    def land(flight, result)
      answer, failure = classify(result)
      @lock.synchronize do
        @flight = nil if @flight.equal?(flight)
        if failure
          @failures += 1
          flight.failure = failure
          flight.number = @failures
          @last_failure = failure
          @retry_at = now + jitter(@backoff)
          @backoff = [@backoff * 2, @intervals.max_backoff].min
        else
          @answer = answer
          @answer_at = now
          @recheck_delay = jitter(@intervals.recheck)
          @last_failure = @retry_at = nil
          @backoff = @intervals.first_backoff
        end
        flight.done = true
        @landed.broadcast
      end
    end

    # An answer, or the failure to back off from. Unimplemented, which is how a 404 arrives, is an
    # answer: the server predates CheckCompatibility. A redirect is unimplemented too, but says the
    # endpoint is misconfigured, so it fails like any other error, as does an answer that lists no
    # package.
    def classify(result)
      case result
      when PROTOCOL::CheckCompatibilityResponse
        if result.packages.empty?
          return [nil, Error.new("CheckCompatibility answered with no packages", code: :internal)]
        end

        packages = {}
        result.packages.each { |entry| packages[entry.name] ||= entry }
        [Answer.new(no_check: false, packages: packages.freeze), nil]
      when Error
        return [nil, result] if result.code != :unimplemented || result.is_a?(Redirect)

        [Answer.new(no_check: true, packages: {}.freeze), nil]
      when Exception then [nil, Error.new("CheckCompatibility raised #{Log.describe(result)}", code: :internal)]
      else [nil, Error.new("CheckCompatibility gave no answer", code: :internal)]
      end
    end

    # Called under the lock. A forked child has no thread for a call its parent made, so it asks
    # again when it must; the answer, from the same server, stays.
    def after_fork
      return if @pid == Process.pid

      @pid = Process.pid
      @flight = nil
      @landed = ConditionVariable.new
    end

    def backing_off? = !@retry_at.nil? && now < @retry_at

    def jitter(seconds) = seconds * (0.8 + (0.4 * @random.rand))

    def timed_out = Error.new("timed out waiting for CheckCompatibility", code: :deadline_exceeded)

    def now = @clock.call

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # One queue's view of the gate, used only by its sender thread. It logs a hold once, again when
    # the facts change, and the hold's end.
    class QueueView
      def initialize(gate, log, package, noun, limit)
        @gate = gate
        @log = log
        @package = package
        @noun = noun
        @limit = limit
        @holding = nil # the hold line logged last, until the hold ends
      end

      # Whether the queue sends now: [nil, nil] to send. Else the refusal, an IncompatibleError or
      # the call's Pug::Error, and the seconds until the gate asks again: the hold's re-check, or
      # the end of the failure backoff.
      def ready = report(@gate.decide(@package, :send, nil))

      # Asks again at once, after a send was answered unimplemented. [nil, nil] when the package
      # still runs, so the unimplemented stands. A hold keeps the items until the delay, and so
      # does the call's error, which leaves the answer every other caller goes on alone.
      def recheck = report(@gate.decide(@package, :recheck, nil))

      # A closed queue's last word on what it holds: nil to send it, else the refusal to report it
      # with. It goes on the answer there is; with none, it asks once, joining a call in flight,
      # failure backoff or not, until deadline.
      def final(deadline) = refusal(@gate.decide(@package, :final, deadline))

      private

      def report(verdict)
        if verdict.refusal.is_a?(Hold)
          line = verdict.refusal.holding(@noun, @limit)
          @log.error(line) unless line == @holding
          @holding = line
        elsif verdict.refusal.nil? && @holding
          @log.info("the server now serves #{@package} minor #{verdict.served}; sending held #{@noun.many}.")
          @holding = nil
        end
        [refusal(verdict), verdict.delay]
      end

      def refusal(verdict) = verdict.refusal.is_a?(Hold) ? verdict.refusal.error : verdict.refusal
    end
  end
end
