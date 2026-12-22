require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"

# computers:images asks the sidecar for each Sprite's image and prints the
# tally. An unanswered Sprite means the operator didn't get the answer they ran
# the task for, so the task fails non-zero after reporting every count.
class ComputersImagesTaskTest < ActiveSupport::TestCase
  include AgentTestHelper

  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("computers:images")
    install_sidecar_settings
    @maya = create_user(name: "Maya").agents.sole
    @theo = create_user(name: "Theo").agents.sole
    @maya.create_computer!(provider: "sprites", state: "on")
    @theo.create_computer!(provider: "sprites", state: "on")
    @first = create_conversation(@maya, durable_id: "12")
    @second = create_conversation(@theo, durable_id: "13")
  end

  teardown do
    remove_sidecar_settings
  end

  test "exits cleanly when the sidecar answers for every Sprite" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({}))
      .to_return(body: { image: CURRENT }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/13/computer").with(query: hash_including({}))
      .to_return(body: { image: nil }.to_json)

    out, = capture_io { Rake::Task["computers:images"].execute }

    assert_match "Sprite images recorded: 1. No image on record: 1. The sidecar could not answer: 0.", out
    assert_equal CURRENT, @first.reload.sprite_image
    assert_nil @second.reload.sprite_image
  end

  test "aborts non-zero with the count when any Sprite goes unanswered" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({}))
      .to_return(body: { image: CURRENT }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/13/computer").with(query: hash_including({}))
      .to_return(status: 500, body: { error: "boom" }.to_json)

    exit_error = nil
    out, err = capture_io do
      exit_error = assert_raises(SystemExit) { Rake::Task["computers:images"].execute }
    end

    assert_not exit_error.success?
    assert_match "Sprite images recorded: 1. No image on record: 0. The sidecar could not answer: 1.", out
    assert_match(/1 Sprite went unanswered/, err)
  end
end
