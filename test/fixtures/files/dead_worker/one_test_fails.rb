# Run only by test/parallel_workers_test.rb, in a process of its own: enough
# tests to run in parallel, one that fails and one skipped. No database.
require "active_support"
require "active_support/test_case"
require "active_support/testing/autorun"
require_relative "../../../test_helpers/parallel_workers"

ParallelWorkers.apply(ActiveSupport::TestCase)

class OneTestFailsTest < ActiveSupport::TestCase
  60.times { |n| test("passes #{n}") { assert true } }
  test("it fails") { flunk "on purpose" }
  test("it is skipped") { skip "on purpose" }
end
