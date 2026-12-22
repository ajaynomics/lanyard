require "test_helper"

# A stalled write to log/test.log on a contended disk held the browser tests'
# server and its cable for seconds (CI 10357, 10390, 10405). Whenever /dev/shm
# is writable, the test log is written to memory instead; the file this process
# has open says where it really goes. CI runs on Linux, so /dev/shm and
# /proc/self/fd are checked unconditionally rather than falling back or skipping.
class TestLogTest < ActiveSupport::TestCase
  test "the test log is written to /dev/shm, off the disk" do
    assert File.writable?("/dev/shm"), "/dev/shm must be writable on Linux so the test log stays off disk"
    assert File.directory?("/proc/self/fd"), "/proc/self/fd must exist on Linux to verify the open test log"

    expected = "/dev/shm"
    assert_equal File.join(expected, "test.log"), Rails.application.paths["log"].first

    open_logs = Dir["/proc/self/fd/*"].filter_map do |fd|
      File.readlink(fd)
    rescue Errno::ENOENT
      nil
    end.grep(%r{/test\.log\z})
    assert_equal [ expected ], open_logs.map { File.dirname(it) }.uniq
  end
end
