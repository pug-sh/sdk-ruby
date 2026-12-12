# frozen_string_literal: true

require "json"
require_relative "test_helper"

class RequiredMinorsTest < Minitest::Test
  # The packages come from the procedures' service paths, which the next test pins to the
  # descriptors, so no package name is typed twice. CheckCompatibility is how the minors are
  # checked, not a package they cover.
  def test_cover_the_packages_the_client_calls
    called = (Pug::RPC::PROCEDURES.keys - [:check_compatibility]).map { |name| Pug::RPC.package(name) }.uniq.sort
    assert_equal called, Pug::Proto::REQUIRED_MINORS.keys.sort
    Pug::Proto::REQUIRED_MINORS.each do |package, minor|
      assert_kind_of Integer, minor, package
      assert_operator minor, :>=, 1, package
    end
  end

  def test_procedures_name_their_service_methods
    pool = Google::Protobuf::DescriptorPool.generated_pool
    Pug::RPC::PROCEDURES.each do |name, (path, request, response)|
      service_name, method_name = path.split("/")
      service = pool.lookup(service_name)
      assert_kind_of Google::Protobuf::ServiceDescriptor, service, name
      method = service.find { |candidate| candidate.name == method_name }
      refute_nil method, name
      assert_equal request.descriptor.name, method.input_type.name, name
      assert_equal response.descriptor.name, method.output_type.name, name
    end
  end

  # Both files come from one run of scripts/gen_protocol.rb; this catches a hand edit to either
  # in a plain test run, where only `make ci` would otherwise.
  def test_match_protocol_json
    protocol = JSON.parse(File.read(File.expand_path("../protocol.json", __dir__)))
    assert_equal({ "format" => 1, "requires" => Pug::Proto::REQUIRED_MINORS, "optional" => {} }, protocol)
  end
end
