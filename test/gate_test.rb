# frozen_string_literal: true

require_relative "test_helper"

class GateTest < Minitest::Test
  include Pug::TestSupport

  V1 = Pug::Proto::Public::Protocol::V1
  CHECK = "public.protocol.v1.ProtocolService/CheckCompatibility"
  EVENTS = "sdk.events.v1"
  MINORS = { EVENTS => 4, "sdk.profiles.v1" => 1, "shared.activity.v1" => 1, "shared.insights.v1" => 1,
             "shared.profiles.v1" => 1 }.freeze
  SDK_LINK = "https://compat.pugs.dev/#sdk-ruby"
  EVENTS_LINK = "https://compat.pugs.dev/#sdk.events.v1"
  KEPT = "They are kept (up to 10000) and sent once the server is upgraded."
  BEHIND = "this server serves sdk.events.v1 minor 3, and sdk-ruby 0.2.1 needs minor 4 or later"
  MISSING = "this server doesn't serve sdk.events.v1 yet, and sdk-ruby 0.2.1 needs minor 4 or later"
  NO_CHECK = "this server doesn't answer CheckCompatibility, so it is older than sdk-ruby 0.2.1 supports"
  REMOVED = "this server no longer serves sdk.events.v1; upgrade sdk-ruby past 0.2.1"
  DISABLED = "this server has sdk.events.v1 turned off"
  UNKNOWN = "this server marks sdk.events.v1 with a status sdk-ruby 0.2.1 doesn't know; upgrade sdk-ruby"

  # The gate decides on this clock, which only the test moves. Its waits are real.
  class Clock
    def initialize
      @now = 1000.0
    end

    def call = @now

    def advance(seconds)
      @now += seconds
    end
  end

  def setup
    @clock = Clock.new
    # Deprecations are warned once per process, so each test starts with none warned.
    Pug::Gate.instance_variable_get(:@warned).clear
    @closers = []
  end

  def teardown
    @closers.each(&:close)
  end

  def test_decides_each_status
    {
      "served at the needed minor" => [[package(EVENTS, 4)], nil],
      "served above it" => [[package(EVENTS, 5)], nil],
      "deprecated at it" => [[package(EVENTS, 4, :PACKAGE_STATUS_DEPRECATED, sunset_date: "2027-01-01")], nil],
      "served below it" => [[package(EVENTS, 3)], "#{BEHIND}. #{SDK_LINK}"],
      "deprecated below it" => [[package(EVENTS, 3, :PACKAGE_STATUS_DEPRECATED)], "#{BEHIND}. #{SDK_LINK}"],
      "not listed" => [[package("sdk.profiles.v1", 1)], "#{MISSING}. #{SDK_LINK}"],
      "disabled" => [[package(EVENTS, 4, :PACKAGE_STATUS_DISABLED)], "#{DISABLED}. #{EVENTS_LINK}"],
      "removed" => [[package(EVENTS, 4, :PACKAGE_STATUS_REMOVED)], "#{REMOVED}. #{EVENTS_LINK}"],
      "unspecified" => [[package(EVENTS, 99, :PACKAGE_STATUS_UNSPECIFIED)], "#{UNKNOWN}. #{EVENTS_LINK}"],
      "a status this release doesn't know" => [[package(EVENTS, 99, 9)], "#{UNKNOWN}. #{EVENTS_LINK}"],
      "listed twice, served first" => [[package(EVENTS, 4), package(EVENTS, 4, :PACKAGE_STATUS_REMOVED)], nil],
      "listed twice, removed first" => [[package(EVENTS, 4, :PACKAGE_STATUS_REMOVED), package(EVENTS, 4)],
                                        "#{REMOVED}. #{EVENTS_LINK}"]
    }.each do |name, (packages, message)|
      pug = gate(answer(*packages))
      if message.nil?
        assert_operator pug.check(EVENTS), :>, 0, name
        next
      end

      error = assert_raises(Pug::IncompatibleError, name) { pug.check(EVENTS) }
      assert_kind_of Pug::Error, error, name
      assert_equal :unimplemented, error.code, name
      assert_equal "unimplemented: #{message}", error.message, name
    end
  end

  # A 404 is the server's answer, not a failure: every package holds, until it is asked again.
  def test_holds_every_package_without_the_check
    pug = gate(Pug::Error.new("HTTP 404", code: :unimplemented))
    MINORS.each_key do |name|
      error = assert_raises(Pug::IncompatibleError, name) { pug.check(name) }
      assert_equal "unimplemented: #{NO_CHECK}. #{SDK_LINK}", error.message
    end
    assert_equal 1, @check.calls
  end

  def test_words_each_hold
    {
      package(EVENTS, 3) => "holding events: #{BEHIND}. #{KEPT} #{SDK_LINK}",
      package("sdk.profiles.v1", 1) => "holding events: #{MISSING}. #{KEPT} #{SDK_LINK}",
      Pug::Error.new("HTTP 404", code: :unimplemented) => "holding events: #{NO_CHECK}. #{KEPT} #{SDK_LINK}",
      package(EVENTS, 4, :PACKAGE_STATUS_REMOVED) => "holding events: #{REMOVED}. #{EVENTS_LINK}",
      package(EVENTS, 4, :PACKAGE_STATUS_DISABLED) => "holding events: #{DISABLED}. #{EVENTS_LINK}",
      package(EVENTS, 4, :PACKAGE_STATUS_UNSPECIFIED) => "holding events: #{UNKNOWN}. #{EVENTS_LINK}"
    }.each do |outcome, line|
      logs.clear
      outcome = answer(outcome) if outcome.is_a?(V1::Package)
      refusal, = gate(outcome).queue(EVENTS, Pug::Batcher::EVENTS, 10_000).ready
      assert_kind_of Pug::IncompatibleError, refusal, line
      assert_equal ["[Pug SDK] #{line}"], logs.errors
    end

    logs.clear
    gate(answer(package("sdk.profiles.v1", 0))).queue("sdk.profiles.v1", Pug::Batcher::IDENTIFIES, 500).ready
    assert_equal ["[Pug SDK] holding identifies: this server serves sdk.profiles.v1 minor 0, and sdk-ruby 0.2.1 " \
                  "needs minor 1 or later. They are kept (up to 500) and sent once the server is upgraded. " \
                  "#{SDK_LINK}"], logs.errors
  end

  def test_shares_one_call
    release = Queue.new
    pug = gate(lambda {
      release.pop
      serving
    })
    readers = Array.new(20) { Thread.new { pug.check(EVENTS) } }
    wait_until { @check.calls == 1 && readers.all? { |reader| reader.status == "sleep" } }
    release << true
    readers.each { |reader| assert_operator reader.value, :>, 0 }
    assert_equal 1, @check.calls
  end

  def test_backs_off_after_failures
    pug = gate(unavailable)
    view = events_queue(pug)
    [5, 10, 20, 40, 80, 160, 300, 300].each_with_index do |delay, index|
      refusal, wait = view.ready
      assert_equal :unavailable, refusal.code
      assert_in_delta delay, wait
      assert_equal index + 1, @check.calls

      @clock.advance(delay - 1)
      refusal, wait = view.ready
      assert_equal :unavailable, refusal.code, "a queue waits out the backoff"
      assert_in_delta 1, wait
      assert_equal index + 1, @check.calls
      @clock.advance(1)
    end

    # A read asks anyway.
    view.ready
    calls = @check.calls
    assert_equal :unavailable, assert_raises(Pug::Error) { pug.check(EVENTS) }.code
    assert_equal calls + 1, @check.calls
  end

  def test_spreads_each_delay_by_a_fifth
    { 0.0 => 4.0, 1.0 => 6.0 }.each do |random, delay|
      _, wait = events_queue(gate(unavailable, random: FixedRandom.new(random))).ready
      assert_in_delta delay, wait
    end
  end

  def test_counts_only_unimplemented_as_older_than_the_check
    {
      "429" => [Pug::Error.new("HTTP 429", code: :unavailable), :unavailable],
      "a 5xx" => [Pug::Error.new("HTTP 500: oops", code: :unknown), :unknown],
      "a network error" => [Pug::Error.new("SocketError: getaddrinfo failed", code: :unavailable), :unavailable],
      "a timeout" => [Pug::Error.new("request timed out", code: :deadline_exceeded), :deadline_exceeded],
      "resource_exhausted" => [Pug::Error.new("too big", code: :resource_exhausted), :resource_exhausted],
      "an error without a code" => [Pug::Error.new("no code"), nil],
      "an answer without packages" => [answer, :internal],
      "a raising call" => [RuntimeError.new("boom"), :internal],
      "a redirect" => [answered([301, { "Location" => "https://pug.example.com/" }, ""]), :unimplemented]
    }.each do |name, (outcome, code)|
      error = assert_raises(Pug::Error, name) { gate(outcome).check(EVENTS) }
      refute_kind_of Pug::IncompatibleError, error, name
      assert_equal [code], [error.code], name
    end
  end

  # A redirect means the endpoint is misconfigured, not that the server is older than the check:
  # it is a failure, retried on the backoff, and the warning says where it pointed. A gateway may
  # put a JSON body on its redirect, which then names the error, and it is still a redirect.
  def test_counts_a_redirect_as_a_failure
    {
      [301, { "Location" => "https://pug.example.com/" }, ""] => "HTTP 301: redirected to https://pug.example.com/",
      [302, { "Content-Type" => "application/json", "Location" => "https://pug.example.com/" },
       '{"message":"Moved"}'] => "Moved"
    }.each do |response, detail|
      logs.clear
      view = events_queue(gate(answered(response)))
      [5, 10].each do |backoff|
        refusal, wait = view.ready
        assert_instance_of Pug::Error, refusal, detail
        assert_equal "unimplemented: #{detail}", refusal.message
        assert_in_delta backoff, wait, 0.001, detail
        @clock.advance(wait)
      end
      assert_equal ["[Pug SDK] CheckCompatibility failed, will retry: Pug::Error: unimplemented: #{detail}"] * 2,
                   logs.warnings
      assert_empty logs.errors, "a redirect was logged as a hold"
    end
  end

  def test_recovers_from_a_raising_call
    pug = gate(RuntimeError.new("boom"), serving)
    view = events_queue(pug)
    refusal, wait = view.ready
    assert_equal "internal: CheckCompatibility raised RuntimeError: boom", refusal.message
    @clock.advance(wait)
    assert_equal [nil, nil], view.ready
  end

  def test_rechecks_a_hold
    pug = gate(answer(package(EVENTS, 3)), serving)
    view = events_queue(pug)
    refusal, wait = view.ready
    assert_kind_of Pug::IncompatibleError, refusal
    assert_in_delta 300, wait

    @clock.advance(299)
    _, wait = view.ready
    assert_in_delta 1, wait
    assert_equal 1, @check.calls

    @clock.advance(1)
    assert_equal [nil, nil], view.ready
    assert_equal 2, @check.calls
    assert_equal ["[Pug SDK] the server now serves sdk.events.v1 minor 4; sending held events."], logs.infos
  end

  def test_refreshes_hourly_in_the_background
    release = Queue.new
    pug = gate(serving, lambda {
      release.pop
      serving
    })
    view = events_queue(pug)
    assert_equal [nil, nil], view.ready
    @clock.advance(3599)
    assert_equal [nil, nil], view.ready
    assert_equal 1, @check.calls

    @clock.advance(1)
    assert_equal [nil, nil], view.ready
    wait_until { @check.calls == 2 }
    assert_equal [nil, nil], view.ready
    assert_operator pug.check(EVENTS), :>, 0
    release << true
    landed(2)
    assert_equal 2, @check.calls
  end

  def test_keeps_the_answer_when_a_refresh_fails
    pug = gate(serving, unavailable, serving)
    view = events_queue(pug)
    view.ready
    @clock.advance(3600)
    view.ready
    landed(2)
    assert_equal 2, @check.calls

    assert_equal [nil, nil], view.ready
    assert_operator pug.check(EVENTS), :>, 0
    @clock.advance(4.9)
    view.ready
    assert_equal 2, @check.calls, "the next refresh waits out the backoff"
    @clock.advance(0.1)
    view.ready
    landed(3)
    assert_equal 3, @check.calls
    assert_empty logs.warnings
  end

  # A failure keeps the answer it knows, a hold included, and its re-check waits out the backoff.
  def test_keeps_a_hold_when_its_recheck_fails
    pug = gate(answer(package(EVENTS, 3)), unavailable, unavailable, serving)
    view = events_queue(pug)
    view.ready
    @clock.advance(300)
    refusal, wait = view.ready
    assert_kind_of Pug::IncompatibleError, refusal
    assert_in_delta 5, wait
    assert_equal 2, @check.calls

    @clock.advance(5)
    assert_raises(Pug::IncompatibleError) { pug.check(EVENTS) }
    assert_equal 3, @check.calls
    @clock.advance(10)
    assert_equal [nil, nil], view.ready
    assert_equal 1, logs.errors.size
    assert_equal 1, logs.infos.size
  end

  def test_a_failed_recheck_decides_nothing
    pug = gate(serving, unavailable)
    view = events_queue(pug)
    view.ready
    refusal, wait = view.recheck
    assert_equal :unavailable, refusal.code
    assert_in_delta 5, wait

    assert_equal [nil, nil], view.ready
    assert_operator pug.check(EVENTS), :>, 0
    _, wait = view.recheck
    assert_in_delta 10, wait
    assert_equal 3, @check.calls
    assert_equal ["[Pug SDK] CheckCompatibility failed, will retry: Pug::Error: unavailable: HTTP 503"] * 2,
                 logs.warnings
  end

  def test_a_recheck_takes_a_fresh_answer
    pug = gate(serving, answer(package(EVENTS, 3)), serving)
    view = events_queue(pug)
    view.ready
    refusal, wait = view.recheck
    assert_kind_of Pug::IncompatibleError, refusal
    assert_in_delta 300, wait
    assert_equal ["[Pug SDK] holding events: #{BEHIND}. #{KEPT} #{SDK_LINK}"], logs.errors

    assert_equal [nil, nil], view.recheck
    assert_equal 3, @check.calls
  end

  def test_warns_about_each_failure_once
    pug = gate(unavailable)
    events = events_queue(pug)
    identifies = pug.queue("sdk.profiles.v1", Pug::Batcher::IDENTIFIES, 10_000)
    events.ready
    identifies.ready
    assert_raises(Pug::Error) { pug.check(EVENTS) }
    assert_equal ["[Pug SDK] CheckCompatibility failed, will retry: Pug::Error: unavailable: HTTP 503"],
                 logs.warnings, "the read's failure is its own error, not a warning"
    @clock.advance(5)
    identifies.ready
    assert_equal 2, logs.warnings.size
  end

  def test_logs_a_hold_once
    pug = gate(answer(package(EVENTS, 3)), answer(package(EVENTS, 4, :PACKAGE_STATUS_REMOVED)), serving,
               answer(package(EVENTS, 3)))
    view = events_queue(pug)
    20.times { view.ready }
    assert_equal ["[Pug SDK] holding events: #{BEHIND}. #{KEPT} #{SDK_LINK}"], logs.errors

    @clock.advance(300)
    view.ready
    assert_equal "[Pug SDK] holding events: #{REMOVED}. #{EVENTS_LINK}", logs.errors.last
    @clock.advance(300)
    assert_equal [nil, nil], view.ready
    assert_equal 1, logs.infos.size

    # The hold ended, so the same hold is logged again.
    @clock.advance(3600)
    view.ready
    landed(4)
    view.ready
    assert_equal 3, logs.errors.size
    assert_equal logs.errors.first, logs.errors.last
  end

  def test_warns_about_a_deprecation_once
    dated = package(EVENTS, 4, :PACKAGE_STATUS_DEPRECATED, sunset_date: "2027-06-01")
    undated = package("shared.insights.v1", 1, :PACKAGE_STATUS_DEPRECATED)
    pug = gate(answer(dated, undated))
    events_queue(pug).ready
    pug.queue(EVENTS, Pug::Batcher::IDENTIFIES, 10_000).ready
    pug.check(EVENTS)
    pug.check("shared.insights.v1")
    gate(answer(dated, undated)).check(EVENTS)
    assert_equal ["[Pug SDK] pug releases from 2027-06-01 may stop serving sdk.events.v1; upgrade sdk-ruby. " \
                  "#{EVENTS_LINK}",
                  "[Pug SDK] this server has deprecated shared.insights.v1; upgrade sdk-ruby. " \
                  "https://compat.pugs.dev/#shared.insights.v1"], logs.warnings
  end

  def test_names_the_sdk_in_the_request
    gate(serving).check(EVENTS)
    request = @check.requests.first
    assert_equal "sdk-ruby", request.sdk
    assert_equal "0.2.1", request.sdk_version
    assert_equal MINORS, request.required_minors.to_h
  end

  def test_prefetches_once_in_the_background
    release = Queue.new
    pug = gate(lambda {
      release.pop
      serving
    })
    assert_equal 0, @check.calls
    pug.prefetch
    pug.prefetch
    wait_until { @check.calls == 1 }
    release << true
    landed(1)
    pug.prefetch
    pug.check(EVENTS)
    assert_equal 1, @check.calls
  end

  # A failed first call isn't made again by later prefetches: the queues ask on their own once
  # the backoff ends.
  def test_does_not_prefetch_again_after_a_failure
    pug = gate(unavailable)
    pug.prefetch
    landed(1)
    @clock.advance(300)
    pug.prefetch
    sleep 0.05
    assert_equal 1, @check.calls
  end

  # The first prefetch makes no call where a send wouldn't ask: during the backoff of a read's
  # failed call, or once a read has an answer.
  def test_prefetches_only_where_a_send_would_ask
    { "during a read's failure backoff" => unavailable, "once a read has an answer" => serving }.each do |name, outcome|
      pug = gate(outcome)
      begin
        pug.check(EVENTS)
      rescue Pug::Error
        nil
      end
      pug.prefetch
      sleep 0.05
      assert_equal 1, @check.calls, name
    end
  end

  # Once it has run, prefetch takes no lock: every track and identify calls it.
  def test_prefetch_takes_no_lock_once_it_has_run
    pug = gate(serving)
    pug.prefetch
    landed(1)
    pug.instance_variable_get(:@lock).synchronize do
      prefetching = Thread.new { pug.prefetch }
      assert prefetching.join(5), "a second prefetch waited for the gate's lock"
    end
  end

  def test_a_read_shares_its_timeout_with_its_rpc
    pug = gate(serving)
    assert_in_delta 5, pug.check(EVENTS), 0.5
    assert_operator pug.check(EVENTS, timeout: 2), :<=, 2
  end

  def test_a_read_that_stops_waiting_leaves_the_call_to_the_others
    release = Queue.new
    pug = gate(lambda {
      release.pop
      serving
    })
    error = assert_raises(Pug::Error) { pug.check(EVENTS, timeout: 0.1) }
    assert_equal :deadline_exceeded, error.code
    refute_kind_of Pug::IncompatibleError, error
    release << true
    landed(1)
    assert_operator pug.check(EVENTS), :>, 0
    assert_equal 1, @check.calls
  end

  def test_final_decides_on_the_answer_it_has
    pug = gate(answer(package(EVENTS, 3)), serving)
    view = events_queue(pug)
    view.ready
    @clock.advance(600)
    assert_kind_of Pug::IncompatibleError, view.final(nil)
    assert_equal 1, @check.calls
  end

  def test_final_asks_once_with_no_answer_even_in_a_backoff
    pug = gate(unavailable, serving)
    view = events_queue(pug)
    view.ready
    assert_nil view.final(nil)
    assert_equal 2, @check.calls
  end

  def test_final_stops_waiting_at_its_deadline
    release = Queue.new
    pug = gate(lambda {
      release.pop
      serving
    })
    started = monotonic
    refusal = events_queue(pug).final(started + 0.2)
    assert_equal :deadline_exceeded, refusal.code
    assert_in_delta 0.2, monotonic - started, 0.15
    release << true
    landed(1)
  end

  def test_a_child_forked_during_a_call_asks_again
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    release = Queue.new
    pug = gate(lambda {
      release.pop
      serving
    }, serving)
    pug.prefetch
    wait_until { @check.calls == 1 }
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(pug.check(EVENTS).positive? && @check.calls == 2 ? "asked" : "did not ask")
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write(Pug::Log.describe(e))
    ensure
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal "asked", reader.read
    Process.wait(pid)
    release << true
    landed(1)
    assert_operator pug.check(EVENTS), :>, 0
    assert_equal 1, @check.calls
  end

  def test_a_child_keeps_its_parents_answer
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    pug = gate(serving)
    pug.check(EVENTS)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(pug.check(EVENTS).positive? && @check.calls == 1 ? "kept" : "asked again")
    rescue Exception => e # rubocop:disable Lint/RescueException
      writer.write(Pug::Log.describe(e))
    ensure
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal "kept", reader.read
    Process.wait(pid)
  end

  def test_a_raising_logger_changes_no_verdict
    raising = Object.new
    %i[info warn error].each { |level| raising.define_singleton_method(level) { |_| raise "logger down" } }
    deprecated = answer(*MINORS.map { |name, minor| package(name, minor, :PACKAGE_STATUS_DEPRECATED) })
    pug = gate(answer(package(EVENTS, 3)), unavailable, deprecated, logger: raising)
    view = events_queue(pug)
    refusal, wait = view.ready
    assert_kind_of Pug::IncompatibleError, refusal
    assert_in_delta 300, wait
    refusal, = view.recheck
    assert_equal :unavailable, refusal.code
    assert_equal [nil, nil], view.recheck
  end

  def test_a_logger_without_info_is_not_told_a_hold_ended
    logger = Class.new do
      attr_reader :calls

      def initialize
        @calls = []
      end

      def warn(message) = @calls << [:warn, message]

      def error(message) = @calls << [:error, message]

      def method_missing(name, *)
        @calls << [name]
        super
      end

      def respond_to_missing?(*) = false
    end.new
    pug = gate(answer(package(EVENTS, 3)), serving, logger: logger)
    view = events_queue(pug)
    view.ready
    @clock.advance(300)
    assert_equal [nil, nil], view.ready
    assert_equal [:error], logger.calls.map(&:first)
  end

  private

  def gate(*outcomes, random: FixedRandom.new(0.5), logger: logs)
    @check = ScriptedCheck.new(*outcomes)
    Pug::Gate.new(call: @check.method(:call), sdk: "sdk-ruby", version: "0.2.1", required_minors: MINORS,
                  timeout: 5, log: Pug::Log.new(logger), random: random, clock: @clock)
  end

  def events_queue(pug) = pug.queue(EVENTS, Pug::Batcher::EVENTS, 10_000)

  def package(name, minor, status = :PACKAGE_STATUS_SERVED, sunset_date: "")
    V1::Package.new(name: name, minor: minor, status: status, sunset_date: sunset_date)
  end

  def answer(*packages) = V1::CheckCompatibilityResponse.new(packages: packages, server_version: "v0.0.81")

  def serving = answer(*MINORS.map { |name, minor| package(name, minor) })

  def unavailable = Pug::Error.new("HTTP 503", code: :unavailable)

  # An outcome that calls CheckCompatibility through Connect, on a server answering every request
  # with response.
  def answered(response)
    server = FakeServer.new { response }
    connect = Pug::Connect.new(server.url, "prv_test", timeout: 5)
    @closers << connect << server
    -> { connect.unary(CHECK, V1::CheckCompatibilityRequest.new, V1::CheckCompatibilityResponse) }
  end

  # Waits for call number calls to start, then for its thread, which has landed the result once it ends.
  def landed(calls)
    wait_until { @check.calls >= calls }
    assert @check.last_thread.join(5), "the call never landed"
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
