require "test_helper"

# Tests run with NullStore. A test that leaves Rails.cache swapped, or leaves
# LocalCache active via an unclosed Rack response body, must fail by name in
# teardown and leave the next test in its worker uncached (otherwise NullStore
# caches writes like Passbolt.sign_in_by_name's entry ids for later tests).
class TestCacheGuardTest < ActiveSupport::TestCase
  test "teardown fails a test that leaves Rails.cache's local cache active and clears it for the next test" do
    leaked_body = nil
    leaky = Class.new(ActiveSupport::TestCase) do
      test "leaves a Rack response body unclosed" do
        status, _, leaked_body = Rails.application.call(Rack::MockRequest.env_for("http://www.example.com/up"))
        assert_equal 200, status
      end
    end

    result = leaky.new("test_leaves_a_Rack_response_body_unclosed").run
    refute result.passed?, "teardown must fail a test that leaves Rails.cache's local cache active"
    assert_match(/left Rails\.cache's local cache active/, result.failure.message)

    Rails.cache.write("after-leaky", "kept")
    assert_nil Rails.cache.read("after-leaky"), "the next test in the worker must start uncached"
  ensure
    leaked_body&.close
    Rails.cache.unset_local_cache if Rails.cache.respond_to?(:unset_local_cache)
  end

  test "teardown fails a test that leaves Rails.cache swapped and restores NullStore" do
    before = Rails.cache
    leaky = Class.new(ActiveSupport::TestCase) do
      test "leaves a memory store installed" do
        Rails.cache = ActiveSupport::Cache::MemoryStore.new
        assert_instance_of ActiveSupport::Cache::MemoryStore, Rails.cache
      end
    end

    result = leaky.new("test_leaves_a_memory_store_installed").run
    refute result.passed?, "teardown must fail a test that leaves Rails.cache swapped"
    assert_match(/left Rails\.cache swapped/, result.failure.message)
    assert_same before, Rails.cache
  ensure
    Rails.cache = before
  end
end
