require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Stops a conversation's Sprite, its files kept: never deletes it.
class ComputerStopJobTest < ActiveJob::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "asks the sidecar to stop each conversation's Sprite, never to delete it, and a conversation it never knew is fine" do
    agent = create_user.agents.sole
    stopped = %w[ 12 13 ].map do |id|
      stub_request(:post, "#{SIDECAR}/v1/conversations/#{id}/computer/stop")
        .with(body: { computer: "assistants-test-b41", actorId: agent.user_id.to_s, workspaceId: agent.id.to_s }.to_json,
              headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(**(id == "13" ? { status: 404, body: { error: "not_found" }.to_json } : { status: 200, body: { stopped: true }.to_json }))
    end

    ComputerStopJob.perform_now(agent, "assistants-test-b41", %w[ 12 13 ])

    stopped.each { assert_requested it }
    assert_not_requested :delete, %r{/computer}
  end

  test "a Sprite on a named service is stopped there" do
    agent = create_user.agents.sole
    stopped = stub_request(:post, "#{SIDECAR}/v1/conversations/12/computer/stop")
      .with(body: { computer: "assistants-test-b41", service: "example", actorId: agent.user_id.to_s, workspaceId: agent.id.to_s }.to_json)
      .to_return(status: 200, body: { stopped: true }.to_json)

    ComputerStopJob.perform_now(agent, "assistants-test-b41", %w[ 12 ], service: "example")

    assert_requested stopped
  end

  # A Sprite still at work (409) or a sidecar not there: tried again later, and reported once the tries run out.
  test "tries again later while its conversation is at work or the sidecar cannot be reached" do
    [ [ 409, "conversation_busy" ], [ 503, "not_ready" ] ].each do |status, error|
      stub_request(:post, %r{/v1/conversations/12/computer/stop}).to_return(status: status, body: { error: error }.to_json)

      assert_enqueued_with(job: ComputerStopJob) do
        ComputerStopJob.perform_now(create_user(email: "retry-#{status}@example.test").agents.sole, "assistants-test-b41", %w[ 12 ])
      end
    end
  end

  # Its agent deleted while it waited: ComputerRemovalJob deletes the Sprites, so this one is dropped.
  test "a stop whose agent was deleted while it waited asks the sidecar nothing and is dropped" do
    agent = create_user.agents.sole
    ComputerStopJob.perform_later(agent, "assistants-test-b41", %w[ 12 ])
    agent.destroy!

    perform_enqueued_jobs(only: ComputerStopJob)

    assert_not_requested :post, %r{/computer/stop}
    assert_no_enqueued_jobs(only: ComputerStopJob)
  end
end
