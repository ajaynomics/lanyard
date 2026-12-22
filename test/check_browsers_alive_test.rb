require "test_helper"
require "etc"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

class CheckBrowsersAliveTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/check-browsers-alive").to_s

  setup do
    @proc_root = Dir.mktmpdir("fake-proc")
  end

  teardown do
    FileUtils.remove_entry(@proc_root) if @proc_root && Dir.exist?(@proc_root)
  end

  test "aborts loudly when proc self/status is missing instead of silently reporting 0 alive" do
    output, status = Open3.capture2e(SCRIPT, Process.pid.to_s, @proc_root)

    assert_not status.success?, "expected non-zero exit when self/status is missing, got:\n#{output}"
    assert_includes output, File.join(@proc_root, "self", "status")
    assert_no_match(/chrome or chromedriver processes alive: 0/, output)
  end

  test "scans the given proc root when self/status is readable" do
    FileUtils.mkdir_p(File.join(@proc_root, "self"))
    File.write(File.join(@proc_root, "self", "status"), "Name:\truby\nState:\tR (running)\nPPid:\t1\n")

    clean_out, clean_status = Open3.capture2e(SCRIPT, "100", @proc_root)
    assert clean_status.success?, "expected clean proc root to succeed, got:\n#{clean_out}"
    assert_includes clean_out, "chrome or chromedriver processes alive: 0"

    FileUtils.mkdir_p(File.join(@proc_root, "200"))
    File.write(File.join(@proc_root, "200", "status"), "Name:\tchromium\nState:\tS (sleeping)\nPPid:\t100\n")

    leaked_out, leaked_status = Open3.capture2e(SCRIPT, "100", @proc_root)
    assert_not leaked_status.success?, "expected browser descendant in proc root to fail, got:\n#{leaked_out}"
    assert_includes leaked_out, "chrome or chromedriver processes alive: 1"
  end

  test "raises on non-ENOENT/ESRCH proc read errors such as EACCES instead of skipping silently" do
    FileUtils.mkdir_p(File.join(@proc_root, "self"))
    File.write(File.join(@proc_root, "self", "status"), "Name:\truby\nState:\tR (running)\nPPid:\t1\n")
    unreadable = File.join(@proc_root, "300", "status")
    FileUtils.mkdir_p(File.dirname(unreadable))
    File.write(unreadable, "Name:\tchromium\nState:\tS (sleeping)\nPPid:\t100\n")
    File.chmod(0o755, @proc_root, File.join(@proc_root, "self"), File.dirname(unreadable))
    File.chmod(0o644, File.join(@proc_root, "self", "status"))
    File.chmod(0o000, unreadable)

    output, status = run_unprivileged(SCRIPT, "100", @proc_root)
    assert_not status.success?, "expected EACCES on #{unreadable} to fail loudly, got:\n#{output}"
    assert_includes output, "Permission denied"
    assert_no_match(/chrome or chromedriver processes alive: 0/, output)
  ensure
    FileUtils.chmod(0o644, unreadable) if unreadable && File.exist?(unreadable)
  end

  private
    def run_unprivileged(*command)
      return Open3.capture2e(*command) unless Process.uid.zero?

      nobody = Etc.getpwnam("nobody")
      Open3.capture2e(
        RbConfig.ruby, "-e",
        "Process::Sys.setgid(#{nobody.gid}); Process::Sys.setuid(#{nobody.uid}); exec(*ARGV)",
        *command
      )
    end
end
