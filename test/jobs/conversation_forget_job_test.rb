require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A deleted agent's conversations are forgotten in the sidecar (agent/forget.mjs),
# as its owner, by their ids: the agent is gone by the time this runs.
class ConversationForgetJobTest < ActiveJob::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "asks the sidecar to forget each conversation, as the deleted agent's owner; one it never knew, or forgot already, is fine" do
    alice = create_user
    forgotten = %w[ 12 13 ].map do |id|
      stub_request(:delete, "#{SIDECAR}/v1/conversations/#{id}")
        .with(query: { actorId: alice.id.to_s, workspaceId: "41" }, headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(**(id == "13" ? { status: 404, body: { error: "not_found" }.to_json } : { status: 202, body: { forgetting: true }.to_json }))
    end

    ConversationForgetJob.perform_now(alice.id, 41, %w[ 12 13 ])

    forgotten.each { assert_requested it }
  end

  test "forgets them after the owner is gone too" do
    alice = User.create!(oidc_sub: "sub-forget", email: "forget@example.test")
    forgotten = stub_request(:delete, "#{SIDECAR}/v1/conversations/12")
      .with(query: { actorId: alice.id.to_s, workspaceId: "41" }).to_return(status: 202, body: { forgetting: true }.to_json)
    ConversationForgetJob.perform_later(alice.id, 41, %w[ 12 ])
    alice.destroy!

    perform_enqueued_jobs(only: ConversationForgetJob)

    assert_requested forgotten
  end

  test "tries again later while the sidecar cannot be reached" do
    stub_request(:delete, %r{/v1/conversations/12}).to_return(status: 503, body: { error: "not_ready" }.to_json)

    assert_enqueued_with(job: ConversationForgetJob) do
      ConversationForgetJob.perform_now(create_user(email: "retry@example.test").id, 41, %w[ 12 ])
    end
  end
end
