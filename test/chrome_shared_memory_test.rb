require "test_helper"
require_relative "test_helpers/chrome_shared_memory"

# The browser tests' Chrome keeps its shared memory in /tmp, on disk, only
# where /dev/shm is too small to hold it.
class ChromeSharedMemoryTest < ActiveSupport::TestCase
  MB = 1024 * 1024

  test "under 512 MB of /dev/shm, Chrome is told to keep its shared memory in /tmp; at 512 MB or more, nothing is added" do
    assert_equal [ "--disable-dev-shm-usage" ], ChromeSharedMemory.arguments(64 * MB)
    assert_equal [ "--disable-dev-shm-usage" ], ChromeSharedMemory.arguments(512 * MB - 1)
    assert_equal [], ChromeSharedMemory.arguments(512 * MB)
    assert_equal [], ChromeSharedMemory.arguments(1024 * MB)
  end

  test "/dev/shm has room for Chrome's profiles from 512 MB" do
    assert_not ChromeSharedMemory.room?(512 * MB - 1)
    assert ChromeSharedMemory.room?(512 * MB)
  end

  test "with several workers, /dev/shm needs room for each of their Chromes" do
    assert_not ChromeSharedMemory.room?(2048 * MB - 1, workers: 4)
    assert ChromeSharedMemory.room?(2048 * MB, workers: 4)
    assert_equal [ "--disable-dev-shm-usage" ], ChromeSharedMemory.arguments(1024 * MB, workers: 4)
  end

  test "a /dev/shm whose size can't be read raises instead of silently falling back to disk" do
    error = assert_raises(RuntimeError) { ChromeSharedMemory.size("/nonexistent/shm") }
    assert_match(%r{df -Pk /nonexistent/shm failed \(exit \d+\)}, error.message)
  end

  test "Selenium Service#env gives chromedriver TMPDIR=/dev/shm even when Ruby's ENV['TMPDIR'] is unset (#1050)" do
    require "selenium-webdriver"
    previous_tmpdir = ENV["TMPDIR"]
    ENV.delete("TMPDIR")

    service = Selenium::WebDriver::Service.chrome(env: { "TMPDIR" => "/dev/shm" })
    assert_equal({ "TMPDIR" => "/dev/shm" }, service.env)

    probe = Selenium::WebDriver::ChildProcess.build("/bin/sh", "-c", 'printf %s "$TMPDIR"')
    probe.env = service.env
    r, w = IO.pipe
    probe.io = w
    probe.start
    w.close
    probe.wait
    assert_equal "/dev/shm", r.read
    assert_nil ENV["TMPDIR"], "Ruby's own ENV['TMPDIR'] stays untouched"
  ensure
    r&.close
    ENV["TMPDIR"] = previous_tmpdir
  end
end
