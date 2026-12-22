require "test_helper"
require_relative "test_helpers/passbolt_test_helper"

# Installing the fake passbolt a second time in the same test (for instance,
# once in setup and again in a test body with a different entry) must tear down
# the first installation before saving the restore point; otherwise teardown
# restores the first fake's PATH, config and resolver into the worker process
# and leaks it to later tests.
class PassboltTestHelperTest < ActiveSupport::TestCase
  include PassboltTestHelper

  test "reinstalling fake passbolt before teardown restores the original environment and removes both temp dirs" do
    original_path = ENV["PATH"]
    original_passbolt = Rails.application.config.x.passbolt.dup
    original_resolver = McpServer::Address.resolver
    first_dir = second_dir = nil

    install_fake_passbolt(name: "First entry", uri: "https://first.example.test")
    first_dir = @passbolt_dir

    install_fake_passbolt(name: "Second entry", uri: "https://second.example.test")
    second_dir = @passbolt_dir

    assert_not File.exist?(first_dir), "replacing fake passbolt should remove the previous temp dir"
    assert_not_includes ENV["PATH"].split(File::PATH_SEPARATOR), first_dir

    remove_fake_passbolt

    assert_equal original_path, ENV["PATH"]
    assert_equal original_passbolt, Rails.application.config.x.passbolt
    assert_nil DurableAssistants::Passbolt.setting(:url)
    assert_equal original_resolver, McpServer::Address.resolver
    assert_not File.exist?(first_dir)
    assert_not File.exist?(second_dir)
  ensure
    ENV["PATH"] = original_path
    Rails.application.config.x.passbolt.replace(original_passbolt)
    McpServer::Address.resolver = original_resolver
    FileUtils.rm_rf(first_dir) if first_dir
    FileUtils.rm_rf(second_dir) if second_dir
    @passbolt_dir = nil
  end

  test "reinstalling fake native vault or removing fake passbolt twice restores the original Native.call" do
    original_path = ENV["PATH"]
    original_passbolt = Rails.application.config.x.passbolt.dup
    original_resolver = McpServer::Address.resolver
    original_native = DurableAssistants::Passbolt::Native.method(:call)
    dirs = []

    install_fake_passbolt(name: "First entry", uri: "https://first.example.test")
    dirs << @passbolt_dir
    install_fake_native_vault { { "name" => "One" } }
    install_fake_native_vault { { "name" => "Two" } }

    install_fake_passbolt(name: "Second entry", uri: "https://second.example.test")
    dirs << @passbolt_dir

    assert_equal original_native, DurableAssistants::Passbolt::Native.method(:call)

    remove_fake_passbolt
    remove_fake_passbolt

    assert_equal original_native, DurableAssistants::Passbolt::Native.method(:call)
    assert_equal original_path, ENV["PATH"]
    assert_equal original_passbolt, Rails.application.config.x.passbolt
    assert_equal original_resolver, McpServer::Address.resolver
  ensure
    DurableAssistants::Passbolt::Native.define_singleton_method(:call, original_native)
    ENV["PATH"] = original_path
    Rails.application.config.x.passbolt.replace(original_passbolt)
    McpServer::Address.resolver = original_resolver
    dirs.each { FileUtils.rm_rf(it) if it }
    @passbolt_dir = nil
    @native_call = nil
  end
end
