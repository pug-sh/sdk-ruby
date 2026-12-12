# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require_relative "test_helper"
require_relative "../scripts/gen_protocol"

class GenProtocolTest < Minitest::Test
  REQUIRES = { "sdk.events.v1" => 0, "shared.profiles.v1" => 0 }.freeze

  def setup
    @dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@dir, File.dirname(GenProtocol::OUTPUT)))
    write_protocol("format" => 1, "requires" => REQUIRES, "optional" => {})
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_fills_minors_from_the_table
    image = image(entry("sdk.events.v1", 3), entry("shared.profiles.v1", 1), entry("sdk.devices.v1", 2))
    GenProtocol.run(image, @dir)

    protocol = read("protocol.json")
    assert_equal <<~JSON, protocol
      {
        "format": 1,
        "requires": {
          "sdk.events.v1": 3,
          "shared.profiles.v1": 1
        },
        "optional": {}
      }
    JSON
    minors = read(GenProtocol::OUTPUT)
    assert_equal({ "sdk.events.v1" => 3, "shared.profiles.v1" => 1 }, pairs(minors))
    assert_includes minors, "DO NOT EDIT"

    GenProtocol.run(image, @dir)
    assert_equal protocol, read("protocol.json"), "a second run rewrites the same bytes"
    assert_equal minors, read(GenProtocol::OUTPUT)
  end

  def test_refuses_a_table_it_cannot_take
    served = entry("shared.profiles.v1", 1)
    {
      "a package the table lacks" => [image(entry("sdk.events.v1", 1)), "shared.profiles.v1"],
      "a removed package" => [image(entry("sdk.events.v1", 1), entry("shared.profiles.v1", 4, removed: true)),
                              "shared.profiles.v1"],
      "minor 0" => [image(entry("sdk.events.v1", 0), served), "sdk.events.v1"],
      "no minor" => [image({ "name" => "sdk.events.v1", "status" => "PACKAGE_STATUS_SERVED" }, served),
                     "sdk.events.v1"],
      "a duplicate entry" => [image(entry("sdk.events.v1", 1), served, entry("sdk.events.v1", 2)), "sdk.events.v1"],
      "no table" => [JSON.generate("file" => [{ "name" => "public/protocol/v1/protocol.proto" }]), GenProtocol::TABLE]
    }.each do |name, (image, named)|
      error = assert_raises(GenProtocol::Refused, name) { GenProtocol.run(image, @dir) }
      assert_includes error.message, named, name
      assert_untouched name
    end
  end

  def test_refuses_a_protocol_json_it_does_not_know
    image = image(entry("sdk.events.v1", 1), entry("shared.profiles.v1", 1))
    {
      "format 2" => [{ "format" => 2, "requires" => REQUIRES, "optional" => {} }, "format"],
      "an optional package" => [{ "format" => 1, "requires" => REQUIRES, "optional" => { "shared.insights.v1" => 0 } },
                                "optional"],
      "no requires" => [{ "format" => 1, "requires" => {}, "optional" => {} }, "requires"]
    }.each do |name, (protocol, field)|
      write_protocol(protocol)
      error = assert_raises(GenProtocol::Refused, name) { GenProtocol.run(image, @dir) }
      assert_includes error.message, field, name
      refute File.exist?(path(GenProtocol::OUTPUT)), name
    end
  end

  private

  def image(*entries)
    JSON.generate("file" => [{ "name" => GenProtocol::TABLE,
                               "options" => { "goPackage" => "example", GenProtocol::EXTENSION => entries } }])
  end

  def entry(name, minor, removed: false)
    { "name" => name, "minor" => minor, "status" => removed ? "PACKAGE_STATUS_REMOVED" : "PACKAGE_STATUS_SERVED" }
  end

  def write_protocol(protocol)
    @written = "#{JSON.pretty_generate(protocol)}\n"
    File.write(path("protocol.json"), @written)
  end

  # A refusal writes nothing, so a failed `make protos` leaves the last good output in place.
  def assert_untouched(name)
    assert_equal @written, read("protocol.json"), name
    refute File.exist?(path(GenProtocol::OUTPUT)), name
  end

  def pairs(source)
    source.scan(/"([^"]+)" => (\d+)/).to_h { |name, minor| [name, Integer(minor)] }
  end

  def read(name) = File.read(path(name))

  def path(name) = File.join(@dir, name)
end
