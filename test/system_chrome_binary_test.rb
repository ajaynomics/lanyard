require "test_helper"
require_relative "test_helpers/system_chrome_binary"

class SystemChromeBinaryTest < ActiveSupport::TestCase
  test "fails loudly when CHROME_BIN is set to a missing or non-executable path" do
    error = assert_raises(RuntimeError) do
      SystemChromeBinary.find!(env: { "CHROME_BIN" => "/nonexistent/chrome-binary" }, candidates: [])
    end
    assert_match(/CHROME_BIN/, error.message)
    assert_match(%r{/nonexistent/chrome-binary}, error.message)
  end

  test "fails loudly when CHROME_BIN is unset and no candidate is executable" do
    error = assert_raises(RuntimeError) do
      SystemChromeBinary.find!(env: {}, candidates: [ "/nonexistent/chromium" ])
    end
    assert_match(/CHROME_BIN/, error.message)
    assert_match(/No executable Chrome/, error.message)
  end

  test "returns the first executable candidate when CHROME_BIN is unset" do
    assert_equal RbConfig.ruby, SystemChromeBinary.find!(env: {}, candidates: [ "/nonexistent/chromium", RbConfig.ruby ])
  end

  test "falls back to an executable Chrome binary on PATH before failing loudly" do
    assert_equal RbConfig.ruby, SystemChromeBinary.find!(
      env: { "PATH" => File.dirname(RbConfig.ruby) },
      candidates: [],
      path_names: [ File.basename(RbConfig.ruby) ]
    )
  end
end
