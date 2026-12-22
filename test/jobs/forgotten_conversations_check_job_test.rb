require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Deleted agents' conversations are deleted at the sidecar's next start
# (agent/forget.mjs). One waiting more than a week is said, every day, to the
# install's alert list; nothing waits silently.
class ForgottenConversationsCheckJobTest < ActiveJob::TestCase
  include AgentTestHelper, ActionMailer::TestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "conversations waiting more than a week are mailed to the alert list, with how many and since when" do
    since = 8.days.ago.change(usec: 0)
    stub_forgotten(waiting: 2, since: since.utc.iso8601(3))

    with_setting(:alerts, :emails, [ "ops@example.test", "oncall@example.test" ]) do
      perform_enqueued_jobs { ForgottenConversationsCheckJob.perform_now }
    end

    mails = ActionMailer::Base.deliveries.last(2)
    assert_equal [ [ "ops@example.test" ], [ "oncall@example.test" ] ], mails.map(&:to)
    assert_equal "Deleted conversations are waiting to be deleted", mails.first.subject
    assert_includes mails.first.body.to_s, "2 deleted conversations"
    assert_includes mails.first.body.to_s, since.utc.to_s
  end

  test "a week or less, or nothing waiting, mails nobody" do
    with_setting(:alerts, :emails, [ "ops@example.test" ]) do
      [ { waiting: 1, since: 6.days.ago.utc.iso8601(3) }, { waiting: 0 } ].each do |answer|
        stub_forgotten(**answer)
        assert_no_enqueued_emails { ForgottenConversationsCheckJob.perform_now }
      end
    end
  end

  test "a sidecar it can't read fails the job, not silently" do
    stub_request(:get, "#{SIDECAR}/v1/forgotten").to_return(status: 503, body: { error: "not_ready" }.to_json)

    assert_raises(DurableAssistants::PiDurable::Client::Error) { ForgottenConversationsCheckJob.perform_now }
  end

  test "it runs every day" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).fetch("production")
    assert_equal "ForgottenConversationsCheckJob", schedule.dig("forgotten_conversations_check", "class")
    assert_match(/\Aevery day/, schedule.dig("forgotten_conversations_check", "schedule"))
  end

  private
    def stub_forgotten(**answer)
      stub_request(:get, "#{SIDECAR}/v1/forgotten").with(headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(status: 200, body: answer.to_json)
    end
end
