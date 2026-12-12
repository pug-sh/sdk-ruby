# frozen_string_literal: true

require_relative "test_helper"

# Batchers holding their queue on the CheckCompatibility gate, on real time with short intervals.
# max_wait outlasts every test, so only the gate's schedule retries a batch.
class BatcherHoldTest < Minitest::Test
  include Pug::TestSupport

  EVENTS = "sdk.events.v1"
  PROFILES = "sdk.profiles.v1"
  HELD = { max_size: 3, max_wait: 60, max_queue_size: 5 }.freeze
  LONG_BACKOFF = SHORT.with(first_backoff: 60, max_backoff: 60)
  UNAVAILABLE = Pug::Error.new("HTTP 503", code: :unavailable)
  UNIMPLEMENTED = Pug::Error.new("HTTP 404", code: :unimplemented)
  SDK_LINK = "https://compat.pugs.dev/#sdk-ruby"
  KEPT = "They are kept (up to 5) and sent once the server is upgraded."
  BEHIND = "this server serves sdk.events.v1 minor 0, and sdk-ruby #{Pug::VERSION} needs minor 1 or later".freeze
  HOLDING = "[Pug SDK] holding events: #{BEHIND}. #{KEPT} #{SDK_LINK}".freeze

  # Counts the batcher's asks of its view, to see what set one off.
  class CountingView
    attr_reader :readies

    def initialize(view)
      @view = view
      @readies = 0
    end

    def ready
      @readies += 1
      @view.ready
    end

    def recheck = @view.recheck

    def final(deadline) = @view.final(deadline)
  end

  def setup
    @sent = Queue.new
    @errors = Queue.new
    @answer = compatible
    @gate = scripted_gate(-> { answer_now })
  end

  def teardown
    @batcher&.close(timeout: 5)
  end

  def test_holds_while_the_server_is_behind
    @answer = compatible(EVENTS => 0)
    b = batcher
    (1..3).each { |i| b.enqueue(i, 1) }
    assert b.flush(timeout: 5)
    assert_empty drain(@sent)
    assert_equal [HOLDING], logs.errors
    @answer = compatible
    assert_equal [1, 2, 3], @sent.pop(timeout: 5)
    assert_equal ["[Pug SDK] the server now serves sdk.events.v1 minor 1; sending held events."], logs.infos
    assert_equal [HOLDING], logs.errors
    assert_empty drain(@errors)
  end

  def test_holds_without_the_check
    @answer = Pug::Error.new("HTTP 404", code: :unimplemented)
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    wait_until { @check.calls >= 3 }
    assert_empty drain(@sent)
    assert_empty drain(@errors)
    assert_equal ["[Pug SDK] holding events: this server doesn't answer CheckCompatibility, so it is older than " \
                  "sdk-ruby #{Pug::VERSION} supports. #{KEPT} #{SDK_LINK}"], logs.errors
  end

  def test_waits_out_check_failures
    @answer = UNAVAILABLE
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    wait_until { @check.calls >= 3 }
    assert_empty drain(@sent)
    @answer = compatible
    assert_equal [1], @sent.pop(timeout: 5)
    assert_empty drain(@errors)
    assert_empty logs.errors
    failed = "[Pug SDK] CheckCompatibility failed, will retry: Pug::Error: unavailable: HTTP 503"
    assert_equal [failed] * (@check.calls - 1), logs.warnings
  end

  def test_a_held_queue_overflows_as_before
    @answer = compatible(EVENTS => 0)
    b = batcher(HELD.merge(max_size: 10, max_queue_size: 3))
    (1..3).each { |i| b.enqueue(i, 1) }
    b.flush(timeout: 5)
    b.enqueue(4, 1)
    b.enqueue(5, 1)
    assert_equal [[Pug::QueueOverflowError, [1]], [Pug::QueueOverflowError, [2]]], dead_letters
    assert_equal ["[Pug SDK] holding events: #{BEHIND}. They are kept (up to 3) and sent once the server is " \
                  "upgraded. #{SDK_LINK}"], logs.errors
  end

  # A size trigger can't send a held queue, so none fires: the gate is asked again only when it said.
  def test_size_triggers_stay_off_while_held
    @gate = scripted_gate(-> { answer_now }, intervals: SHORT.with(recheck: 60))
    @answer = compatible(EVENTS => 0)
    view = CountingView.new(@gate.queue(EVENTS, Pug::Batcher::EVENTS, 5))
    b = batcher(gate: view)
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    (2..5).each { |i| b.enqueue(i, 1) }
    sleep 0.1
    assert_equal 1, view.readies
    assert_empty drain(@sent)
  end

  # The last flush waits for the gate no longer than close does.
  def test_close_bounds_the_last_ask_by_its_deadline
    release = Queue.new
    @answer = lambda {
      release.pop
      compatible
    }
    b = batcher
    b.enqueue(1, 1)
    b.close(timeout: 0.1)
    sender = b.instance_variable_get(:@thread)
    assert sender.nil? || sender.join(2), "the sender outlived close's deadline"
    assert_equal [[1]], drain(@errors).map(&:last)
  ensure
    release << true
  end

  def test_close_while_held_reports_held_items
    @answer = compatible(EVENTS => 0)
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    b.enqueue(2, 1)
    b.close(timeout: 5)
    (error, items), *rest = drain(@errors)
    assert_empty rest
    assert_equal [Pug::IncompatibleError, [1, 2]], [error.class, items]
    assert_equal "[Pug SDK] Client closed, 2 events dropped without a send: Pug::IncompatibleError: unimplemented: " \
                 "#{BEHIND}. #{SDK_LINK}", logs.errors.last
    assert_empty drain(@sent)
  end

  def test_close_asks_once_with_no_answer
    b = batcher
    b.enqueue(1, 1)
    b.close(timeout: 5)
    assert_equal [[1]], drain(@sent)
    assert_equal 1, @check.calls
  end

  def test_close_during_a_failure_backoff_asks_once
    @gate = scripted_gate(-> { answer_now }, intervals: LONG_BACKOFF)
    @answer = UNAVAILABLE
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    @answer = compatible
    b.close(timeout: 5)
    assert_equal [[1]], drain(@sent)
    assert_equal 2, @check.calls
  end

  def test_close_reports_held_items_with_a_failed_ask
    @gate = scripted_gate(-> { answer_now }, intervals: LONG_BACKOFF)
    @answer = UNAVAILABLE
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    b.close(timeout: 5)
    assert_equal [[UNAVAILABLE, [1]]], drain(@errors)
    assert_equal "[Pug SDK] Client closed, 1 event dropped without a send: Pug::Error: unavailable: HTTP 503",
                 logs.errors.last
    assert_equal 2, @check.calls
  end

  # A refusal whose retry is already due tries again at once, rather than waiting for max_wait.
  def test_a_refusal_already_due_retries_at_once
    @gate = scripted_gate(compatible(EVENTS => 0), compatible, intervals: SHORT.with(recheck: 0))
    b = batcher
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    assert_equal [1], @sent.pop(timeout: 5)
  end

  def test_an_unimplemented_send_held_on_its_recheck_is_kept
    b = batcher(&unimplemented_once(compatible(EVENTS => 0)))
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    assert_empty drain(@errors)
    assert_equal 2, @check.calls
    assert_equal [HOLDING], logs.errors
    assert_equal ["[Pug SDK] Unimplemented error sending 1 event, will retry: Pug::Error: unimplemented: HTTP 404"],
                 logs.warnings
    @answer = compatible
    assert_equal [1], @sent.pop(timeout: 5)
    assert_empty drain(@errors)
  end

  def test_a_hold_on_a_recheck_keeps_the_chunks_behind_it_in_order
    @answer = compatible(EVENTS => 0)
    b = batcher(HELD.merge(max_size: 2, max_queue_size: 9), &unimplemented_once(compatible(EVENTS => 0)))
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    # Held, so the next two queue behind it without a size trigger: chunks 1,2 and 3.
    b.enqueue(2, 1)
    b.enqueue(3, 1)
    @answer = compatible
    wait_until { logs.warnings.any?(/Unimplemented error sending 2 events/) }
    assert_empty drain(@sent)
    @answer = compatible
    assert_equal [[1, 2], [3]], [@sent.pop(timeout: 5), @sent.pop(timeout: 5)]
    assert_empty drain(@errors)
  end

  def test_an_unimplemented_send_the_server_still_serves_is_dropped
    b = batcher(&unimplemented_once(compatible))
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    assert_equal [[UNIMPLEMENTED, [1]]], drain(@errors)
    assert_equal 2, @check.calls
    assert_equal ["[Pug SDK] Permanent error, 1 event dropped (will NOT retry): Pug::Error: unimplemented: HTTP 404"],
                 logs.errors
  end

  def test_a_batch_answered_unimplemented_whose_re_ask_fails_is_kept
    b = batcher(&unimplemented_once(UNAVAILABLE))
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    assert_empty drain(@errors)
    assert_equal [1], @sent.pop(timeout: 5)
    assert_empty drain(@errors)
    assert_equal ["[Pug SDK] CheckCompatibility failed, will retry: Pug::Error: unavailable: HTTP 503",
                  "[Pug SDK] Unimplemented error sending 1 event, will retry: Pug::Error: unimplemented: HTTP 404"],
                 logs.warnings
  end

  def test_close_reports_an_unimplemented_send_with_its_fresh_hold
    b = batcher(&unimplemented_once(compatible(EVENTS => 0)))
    b.enqueue(1, 1)
    b.close(timeout: 5)
    (error, items), *rest = drain(@errors)
    assert_empty rest
    assert_equal [Pug::IncompatibleError, [1]], [error.class, items]
    assert_equal "[Pug SDK] Client closed, 1 event dropped after a send answered unimplemented: " \
                 "Pug::IncompatibleError: unimplemented: #{BEHIND}. #{SDK_LINK}", logs.errors.last
  end

  def test_close_reports_an_unimplemented_send_with_its_own_error_when_the_re_ask_fails
    b = batcher(&unimplemented_once(UNAVAILABLE))
    b.enqueue(1, 1)
    b.close(timeout: 5)
    assert_equal [[UNIMPLEMENTED, [1]]], drain(@errors)
    assert_equal "[Pug SDK] Client closed, 1 event dropped after a send answered unimplemented: " \
                 "Pug::Error: unimplemented: HTTP 404", logs.errors.last
  end

  # Only unimplemented contradicts the gate's answer. Any other error goes as before, without
  # asking the gate again.
  def test_other_send_errors_leave_the_gate_alone
    errors = [UNAVAILABLE, Pug::Error.new("bad", code: :invalid_argument)]
    b = batcher { |_| raise errors.shift }
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    b.flush(timeout: 5)
    assert_equal [[Pug::Error, [1]]], dead_letters
    assert_equal 1, @check.calls
  end

  def test_close_reports_the_chunks_behind_a_held_one
    @gate = scripted_gate(-> { answer_now }, intervals: LONG_BACKOFF)
    @answer = UNAVAILABLE
    b = batcher(HELD.merge(max_size: 1, max_queue_size: 9), &unimplemented_once(compatible(EVENTS => 0)))
    # A failed check turns the backoff on, so the next two queue without a size trigger.
    b.enqueue(1, 1)
    b.flush(timeout: 5)
    b.enqueue(2, 1)
    b.enqueue(3, 1)
    @answer = compatible
    b.close(timeout: 5)
    assert_equal [[Pug::IncompatibleError, [1]], [Pug::ClosedError, [2, 3]]], dead_letters
    assert_empty drain(@sent)
  end

  def test_close_during_the_re_ask_reports_the_batch
    release = Queue.new
    b = batcher(&unimplemented_once(lambda {
      release.pop
      compatible
    }))
    b.enqueue(1, 1)
    flusher = Thread.new { b.flush(timeout: 5) }
    wait_until { @check.calls == 2 }
    refute b.close(timeout: 0.1)
    assert_equal [[UNIMPLEMENTED, [1]]], drain(@errors)
    assert_equal "[Pug SDK] Client closed, 1 event dropped after a send answered unimplemented: " \
                 "Pug::Error: unimplemented: HTTP 404", logs.errors.last
    release << true
    flusher.join(5)
    wait_until { !b.instance_variable_get(:@thread)&.alive? }
    assert_empty drain(@errors), "the batch was reported twice"
    assert_empty drain(@sent)
  end

  # Close reported a batch whose send outlived it, so that send's unimplemented asks the gate nothing.
  def test_a_send_that_outlives_close_asks_the_gate_nothing
    release = Queue.new
    b = batcher do |_|
      release.pop
      raise UNIMPLEMENTED
    end
    b.enqueue(1, 1)
    refute b.close(timeout: 0.5)
    assert_equal [[Pug::ClosedError, [1]]], dead_letters
    release << true
    wait_until { !b.instance_variable_get(:@thread)&.alive? }
    assert_equal 1, @check.calls
    assert_empty drain(@errors)
  end

  def test_a_partial_identify_answered_unimplemented_rechecks
    calls = 0
    b = batcher(HELD.merge(max_size: 10), noun: Pug::Batcher::IDENTIFIES, package: PROFILES) do |items|
      calls += 1
      if calls == 1
        @answer = compatible(PROFILES => 0)
        raise Pug::Batcher::PartialSendError.new(2), cause: UNIMPLEMENTED
      end
      @sent << items
    end
    (1..4).each { |i| b.enqueue(i, 1) }
    b.flush(timeout: 5)
    assert_empty drain(@errors)
    @answer = compatible
    assert_equal [3, 4], @sent.pop(timeout: 5)
    assert_empty drain(@errors)
  end

  private

  def batcher(config = HELD, noun: Pug::Batcher::EVENTS, package: EVENTS, gate: nil, &sink)
    sink ||= ->(items) { @sent << items }
    gate ||= @gate.queue(package, noun, config[:max_queue_size])
    @batcher = Pug::Batcher.new(sink, config, ->(error, items) { @errors << [error, items] }, Pug::Log.new(logs),
                                noun: noun, gate: gate)
  end

  # The check's answer: a response, an exception to raise, or a Proc to run first, which may block.
  def answer_now = @answer.is_a?(Proc) ? @answer.call : @answer

  # A sink that answers its first send unimplemented, after moving the check's answer to answer,
  # and delivers every later one.
  def unimplemented_once(answer)
    calls = 0
    lambda do |items|
      calls += 1
      if calls == 1
        @answer = answer
        raise UNIMPLEMENTED
      end
      @sent << items
    end
  end

  # Each dead letter so far, as its error class and items.
  def dead_letters = drain(@errors).map { |error, items| [error.class, items] }

  def drain(queue)
    Array.new(queue.size) { queue.pop }
  end
end
