require "test_helper"

class ParallelWorkersTest < ActiveSupport::TestCase
  FIXTURES = Rails.root.join("test/fixtures/files/dead_worker")
  DEADLINE = 120 # seconds; each run takes about one

  test "a test worker that dies fails the run, naming its test, instead of hanging" do
    status, out = run_fixture("one_worker_dies.rb")

    assert status, "the run hung on the dead worker's queue"
    assert_equal 1, status.exitstatus, out.last(2_000)
    assert_match(/its_worker_dies.*result not reported/m, out)
  end

  test "a failing test names the worker it ran on, beside the run's seed" do
    status, out = run_fixture("one_test_fails.rb")

    assert_equal 1, status&.exitstatus, out.last(2_000)
    assert_match(/^Run options: .*--seed \d+/, out)
    assert_match(/^OneTestFailsTest#test_it_fails failed on worker \d+$/, out)
    assert_no_match(/test_passes_\d+ failed/, out)
    assert_no_match(/test_it_is_skipped failed/, out, "a skip is no failure")
  end

  test "a serial run, with no workers, names none" do
    status, out = run_fixture("one_test_fails.rb", workers: 1)

    assert_equal 1, status&.exitstatus, out.last(2_000)
    assert_match "OneTestFailsTest#test_it_fails", out
    assert_no_match "failed on worker", out
  end

  private
    def run_fixture(file, workers: 2)
      Tempfile.create("parallel-workers") do |log|
        # Its own process group, and a file rather than a pipe: a hung run's
        # idle workers outlive its main process and would hold a pipe open.
        pid = Process.spawn({ "PARALLEL_WORKERS" => workers.to_s }, RbConfig.ruby, FIXTURES.join(file).to_s, chdir: Rails.root.to_s, pgroup: true, out: log.path, err: [ :child, :out ])
        status = begin
          Timeout.timeout(DEADLINE) { Process.wait2(pid).last }
        rescue Timeout::Error
          nil
        ensure
          begin
            Process.kill(:KILL, -pid)
          rescue Errno::ESRCH
            nil
          end
          begin
            Process.wait(pid)
          rescue Errno::ECHILD
            nil
          end
        end
        [ status, File.read(log.path) ]
      end
    end
end
