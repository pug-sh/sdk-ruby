# frozen_string_literal: true

require_relative "test_helper"

# The client and the CheckCompatibility gate: what asks it, and what a hold or a failed call does
# to reads, queues and close.
class CompatTest < Minitest::Test
  include Pug::TestSupport

  ProfilesV1 = Pug::Proto::Shared::Profiles::V1
  CHECK = FakeServer::CHECK_PATH
  EVENTS = "sdk.events.v1"
  IDENTIFIES = "sdk.profiles.v1"
  PROFILES = "shared.profiles.v1"
  INSIGHTS = "shared.insights.v1"
  PROTO = { "Content-Type" => "application/proto" }.freeze
  SDK_LINK = "https://compat.pugs.dev/#sdk-ruby"

  # Every read, by the procedure it calls.
  READS = {
    profiles_get: ->(pug) { pug.profiles.get("p1") },
    profiles_get_by_external_id: ->(pug) { pug.profiles.get_by_external_id("user_42") },
    profiles_delete: ->(pug) { pug.profiles.delete("p1") },
    profiles_list: ->(pug) { pug.profiles.list.first },
    activity_feed: ->(pug) { pug.activity.feed(distinct_id: "p1") },
    activity_event_explorer: ->(pug) { pug.activity.event_explorer({}) },
    activity_heatmap: ->(pug) { pug.activity.heatmap(distinct_id: "p1") },
    activity_profile_sessions: ->(pug) { pug.activity.profile_sessions(distinct_id: "p1") },
    activity_profile_stats: ->(pug) { pug.activity.profile_stats(distinct_id: "p1") },
    activity_filter_schema: ->(pug) { pug.activity.filter_schema },
    activity_property_values: ->(pug) { pug.activity.property_values({}) },
    insights_query: ->(pug) { pug.insights.query({}) },
    insights_segment_users: ->(pug) { pug.insights.segment_users({}) },
    insights_filter_schema: ->(pug) { pug.insights.filter_schema },
    insights_property_values: ->(pug) { pug.insights.property_values({}) }
  }.freeze

  def teardown
    @client&.close(timeout: 5)
    @server&.close
  end

  def need(package) = Pug::Proto::REQUIRED_MINORS.fetch(package)

  # An answer serving package one minor short of what this release needs.
  def behind(package) = compatible(package => need(package) - 1)

  # A client whose sends and checks go to a FakeRPC, which answers the check with check.
  def client(check: compatible, **, &handler)
    @client = Pug::Client.new(api_key: "prv_test", endpoint: "http://localhost:1", logger: logs, **)
    @rpc = FakeRPC.new(check: check, &handler)
    @client.instance_variable_set(:@rpc, @rpc)
    @client
  end

  # A client of a FakeServer that answers CheckCompatibility with check, or with check nil
  # leaves it to the handler.
  def served(check: compatible, **, &handler)
    @server = FakeServer.new(check: check, &handler)
    @client = Pug::Client.new(api_key: "prv_test", endpoint: @server.url, logger: logs, **)
  end

  def ok(message) = [200, PROTO, message.class.encode(message)]

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def test_every_read_is_listed
    sends = %i[batch_create identify batch_identify check_compatibility]
    assert_equal (Pug::RPC::PROCEDURES.keys - sends).sort, READS.keys.sort
  end

  def test_each_read_checks_its_package
    READS.each do |name, read|
      package = Pug::RPC.package(name)
      pug = served(check: behind(package)) { [500, {}, ""] }
      error = assert_raises(Pug::IncompatibleError, name.to_s) { read.call(pug) }
      assert_includes error.message, "serves #{package} minor #{need(package) - 1},", name
      assert_empty @server.requests, name
      teardown
    end
    @client = @server = nil
  end

  # A hold fails a read at once, and leaves the other packages' reads running on the same answer.
  def test_reads_fail_at_once_while_their_package_holds
    pug = served(check: behind(INSIGHTS)) { ok(ProfilesV1::GetResponse.new(profile: { id: "p1" })) }
    error = assert_raises(Pug::IncompatibleError) { pug.insights.query({}) }
    assert_equal :unimplemented, error.code
    assert_equal "unimplemented: this server serves #{INSIGHTS} minor #{need(INSIGHTS) - 1}, and sdk-ruby " \
                 "#{Pug::VERSION} needs minor #{need(INSIGHTS)} or later. #{SDK_LINK}", error.message
    assert_equal "p1", pug.profiles.get("p1").id
    assert_equal ["/shared.profiles.v1.ProfilesService/Get"], @server.requests.map(&:path)
    assert_equal 1, @server.checks.size
  end

  # With no answer, a read asks and waits for one, within its timeout.
  def test_a_read_asks_first_within_its_timeout
    release = Queue.new
    pug = served(check: nil, timeout: 0.2) do |request|
      release.pop if request.path == CHECK
      ok(ProfilesV1::GetResponse.new)
    end
    started = monotonic
    error = assert_raises(Pug::Error) { pug.profiles.get("p1") }
    assert_equal :deadline_exceeded, error.code
    assert_operator monotonic - started, :<, 0.9
    assert_equal [CHECK], @server.requests.map(&:path)
  ensure
    release << true
  end

  # A failed call fails a read with the call's own error, and the next read asks again.
  def test_a_read_fails_with_the_calls_own_error
    pug = served(check: nil) do |request|
      request.path == CHECK ? [503, {}, "down"] : ok(ProfilesV1::GetResponse.new)
    end
    2.times do |i|
      error = assert_raises(Pug::Error) { pug.profiles.get("p1") }
      assert_equal [Pug::Error, :unavailable], [error.class, error.code], "read #{i + 1}"
    end
    assert_equal [CHECK, CHECK], @server.requests.map(&:path)
  end

  def test_reads_work_after_close
    pug = served { ok(ProfilesV1::GetResponse.new(profile: { id: "p1" })) }
    assert pug.close(timeout: 5)
    assert_equal "p1", pug.profiles.get("p1").id
  end

  # The first call waits for the first item accepted for sending: not new, and not a call that
  # drops its input. It goes out at once, not with the batch.
  def test_the_first_check_waits_for_the_first_item_accepted
    { "track" => [->(pug) { pug.track("", "my.custom") }, ->(pug) { pug.track("user_42", "my.custom") }],
      "identify" => [->(pug) { pug.identify("") }, ->(pug) { pug.identify("user_42") }] }.each do |name, calls|
      dropped, accepted = calls
      pug = client
      dropped.call(pug)
      sleep 0.05
      assert_equal 0, @rpc.check.calls, "#{name} asked after a call that dropped its input"
      accepted.call(pug)
      wait_until { @rpc.check.calls == 1 }
      assert_empty @rpc.recorded, "#{name} sent with the check"
      teardown
    end
    @client = nil
  end

  def test_each_queue_checks_its_package
    { EVENTS => :batch_identify, IDENTIFIES => :batch_create }.each do |held, sent|
      pug = client(check: behind(held))
      pug.track("user_42", "my.custom")
      pug.identify("user_42")
      pug.flush(timeout: 5)
      assert_equal [sent], @rpc.recorded.map(&:first), "with #{held} held"
      teardown
    end
    @client = nil
  end

  # A held queue keeps its items and logs the hold once. Close hands them to on_error with it.
  def test_on_error_receives_held_items_at_close
    failures = Queue.new
    pug = client(check: behind(EVENTS), batch: { max_queue_size: 50 },
                 on_error: ->(error, lost) { failures << [error, lost] })
    2.times { pug.track("user_42", "my.custom") }
    2.times { pug.flush(timeout: 5) }
    hold = "this server serves #{EVENTS} minor #{need(EVENTS) - 1}, and sdk-ruby #{Pug::VERSION} needs minor " \
           "#{need(EVENTS)} or later"
    assert_equal ["[Pug SDK] holding events: #{hold}. They are kept (up to 50) and sent once the server is " \
                  "upgraded. #{SDK_LINK}"], logs.errors
    assert pug.close(timeout: 5)
    error, lost = failures.pop(timeout: 5)
    assert_kind_of Pug::IncompatibleError, error
    assert_equal "unimplemented: #{hold}. #{SDK_LINK}", error.message
    assert_equal 2, lost.events.size
    assert_empty failures
    assert_empty @rpc.recorded
  end

  # Close returns by its deadline while the first call hangs, and reports what it held.
  def test_close_while_the_first_check_hangs
    release = Queue.new
    lost = Queue.new
    hang = lambda do
      release.pop
      compatible
    end
    pug = client(check: hang, on_error: ->(_error, undelivered) { lost << undelivered })
    pug.track("user_42", "my.custom")
    pug.identify("user_42")
    started = monotonic
    pug.close(timeout: 0.3)
    assert_operator monotonic - started, :<, 1.3
    wait_until { lost.size == 2 }
    reports = Array.new(lost.size) { lost.pop }
    assert_equal(["my.custom"], reports.flat_map { |undelivered| undelivered.events.map(&:kind) })
    assert_equal(["user_42"], reports.flat_map { |undelivered| undelivered.identifies.map(&:external_id) })
    assert_equal 1, @rpc.check.calls
    # Each queue's last ask ended at the deadline too, rather than one client timeout later.
    %i[@event_queue @identify_queue].each do |queue|
      sender = pug.instance_variable_get(queue).instance_variable_get(:@thread)
      assert sender.nil? || sender.join(2), "#{queue}'s sender outlived close's deadline"
    end
  ensure
    release << true
  end
end
