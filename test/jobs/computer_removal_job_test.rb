require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ComputerRemovalJobTest < ActiveJob::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "asks the sidecar to delete each conversation's Sprite, as the deleted agent's owner, and a conversation it never knew is fine" do
    alice = create_user
    removed = %w[ 12 13 ].map do |id|
      stub_request(:delete, "#{SIDECAR}/v1/conversations/#{id}/computer")
        .with(query: { actorId: alice.id.to_s, workspaceId: "41", computer: "assistants-test-b41" },
              headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
        .to_return(**(id == "13" ? { status: 404, body: { error: "not_found" }.to_json } : { status: 200, body: { removed: true }.to_json }))
    end

    ComputerRemovalJob.perform_now(alice.id, 41, "assistants-test-b41", %w[ 12 13 ])

    removed.each { assert_requested it }
  end

  test "removes the Sprite after its owner is gone, as a closed account leaves it" do
    alice = User.create!(oidc_sub: "sub-gone", email: "gone@example.test")
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: { actorId: alice.id.to_s, workspaceId: "41", computer: "assistants-test-b41" })
      .to_return(status: 200, body: { removed: true }.to_json)
    ComputerRemovalJob.perform_later(alice.id, 41, "assistants-test-b41", %w[ 12 ])
    alice.destroy!

    perform_enqueued_jobs(only: ComputerRemovalJob)

    assert_requested removed
  end

  test "a removal enqueued with the owner's record, before the job took ids, still runs" do
    alice = create_user(email: "alice@example.test")
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: { actorId: alice.id.to_s, workspaceId: "41", computer: "assistants-test-b41" })
      .to_return(status: 200, body: { removed: true }.to_json)

    ComputerRemovalJob.perform_now(alice, 41, "assistants-test-b41", %w[ 12 ])

    assert_requested removed
  end

  test "a boxd machine is removed on boxd" do
    alice = create_user
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: { actorId: alice.id.to_s, workspaceId: "41", computer: "assistants-test-b41", platform: "boxd" })
      .to_return(status: 200, body: { removed: true }.to_json)

    ComputerRemovalJob.perform_now(alice.id, 41, "assistants-test-b41", %w[ 12 ], "boxd")

    assert_requested removed
  end

  test "a Sprite on a named service is removed there" do
    alice = create_user
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer")
      .with(query: { actorId: alice.id.to_s, workspaceId: "41", computer: "assistants-test-b41", service: "example" })
      .to_return(status: 200, body: { removed: true }.to_json)

    ComputerRemovalJob.perform_now(alice.id, 41, "assistants-test-b41", %w[ 12 ], service: "example")

    assert_requested removed
  end

  # A deleted agent's conversations are forgotten only once its Sprites are gone: the sidecar removes one by its conversation.
  test "after removing a deleted agent's Sprites, its conversations are forgotten, and only when asked to" do
    alice = create_user
    stub_request(:delete, %r{/v1/conversations/1[23]/computer}).to_return(status: 200, body: { removed: true }.to_json)

    assert_enqueued_with(job: ConversationForgetJob, args: [ alice.id, 41, %w[ 12 13 ] ]) do
      ComputerRemovalJob.perform_now(alice.id, 41, "assistants-test-b41", %w[ 12 13 ], forget: true)
    end
    assert_no_enqueued_jobs(only: ConversationForgetJob) { ComputerRemovalJob.perform_now(alice.id, 41, "assistants-test-b41", %w[ 12 ]) }
  end

  test "a Sprite not removed yet forgets nothing" do
    stub_request(:delete, %r{/v1/conversations/12/computer}).to_return(status: 503, body: { error: "not_ready" }.to_json)

    assert_no_enqueued_jobs(only: ConversationForgetJob) do
      ComputerRemovalJob.perform_now(create_user(email: "later@example.test").id, 41, "assistants-test-b41", %w[ 12 ], forget: true)
    end
  end

  test "tries again later while the sidecar cannot be reached" do
    stub_request(:delete, %r{/v1/conversations/12/computer}).to_return(status: 503, body: { error: "not_ready" }.to_json)

    assert_enqueued_with(job: ComputerRemovalJob) do
      ComputerRemovalJob.perform_now(create_user(email: "retry@example.test").id, 41, "assistants-test-b41", %w[ 12 ])
    end
  end
end
