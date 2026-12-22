# Run only by test/parallel_workers_test.rb, in a process of its own: enough
# tests to run in parallel, and one that kills the worker it runs in. No
# database, so it never touches the suite's own.
require "active_support"
require "active_support/test_case"
require "active_support/testing/autorun"
require_relative "../../../test_helpers/parallel_workers"

ParallelWorkers.apply(ActiveSupport::TestCase)

class OneWorkerDiesTest < ActiveSupport::TestCase
  60.times { |n| test("passes #{n}") { assert true } }
  test("its worker dies") { Process.kill(:KILL, Process.pid) }
end
