require "test_helper"

# A job tried again without end is never silent. Each one is listed here with
# its reason, and it reports a failed try (Rails.error), so a retry that can't
# succeed is seen rather than left to run every minute for ever. A new one
# fails this test until it is listed.
class UnlimitedRetriesTest < ActiveSupport::TestCase
  UNLIMITED = {
    "app/jobs/conversation_holding_job.rb" => "a pause or resume must finish once the sidecar answers again; " \
      "a refusal for good is reported once and what is held still goes (Conversation::Holding::PullBackRefused), " \
      "and a refused token after AUTH_ATTEMPTS tries (ConversationHoldingJob::AuthRefused)"
  }.freeze

  test "every job tried again without end is listed with its reason" do
    found = Dir[Rails.root.join("app/jobs/**/*.rb")].select { File.read(it).match?(/attempts:\s*:unlimited/) }
      .map { Pathname(it).relative_path_from(Rails.root).to_s }.sort

    assert_not_empty found, "the scan finds nothing: the pattern no longer matches"
    assert_equal UNLIMITED.keys.sort, found
    UNLIMITED.each_value { assert_predicate it, :present? }
  end

  test "every job tried again without end reports a failed try" do
    UNLIMITED.each_key do |path|
      assert_match(/Rails\.error\.report/, Rails.root.join(path).read, "#{path} retries without end and reports nothing")
    end
  end
end
