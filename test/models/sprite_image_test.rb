require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Each conversation's Sprite runs the image the Sprites platform made it from
# (Conversation#sprite_image); the backfill records kept and unstarted Sprites.
class SpriteImageTest < ActiveSupport::TestCase
  include AgentTestHelper

  OLD = "registry.example/acme/assistants-agent:1111111".freeze
  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    @agent = create_user(name: "Maya", email: "member@example.com").agents.sole
    @conversation = create_conversation(@agent)
    @branch = @agent.conversations.create!(parent: @conversation, root: @conversation, request_id: "branch", durable_id: "13")
  end

  teardown { remove_sidecar_settings }

  # On the live install, two configured_ssh computers keep their agents' Sprites for
  # the screen, which the sidecar never wakes: only the backfill reports them.
  test "the backfill records each kept Sprite's image, again after a remake, and goes past what it cannot learn" do
    configured = { workspace_id: @agent.workspace_id.to_s, agent_ids: @agent.id.to_s, host: "work.example.test", user: "runner",
                   base: "/srv/work", keyring: "configured-review" }
    local = create_user(name: "Cy").agents.sole
    local.create_computer!(provider: "local", state: "on")
    create_conversation(local, durable_id: "21")
    @agent.conversations.create!(parent: @conversation, root: @conversation, request_id: "gone", durable_id: "14")
    with_setting(:pi_durable, :computers, %w[ sprites ssh configured_ssh ]) do
      with_setting(:pi_durable, :configured_ssh, configured) do
        computer = @agent.create_computer!(provider: "configured_ssh", state: "on")
        assert computer.retains_browser?
        @conversation.record_sprite_image(OLD)
        lookup = ->(id) { stub_request(:get, "#{SIDECAR}/v1/conversations/#{id}/computer").with(query: hash_including(computer: computer.name)) }
        lookup.("12").to_return(body: { waking: nil, image: CURRENT }.to_json)
        lookup.("13").to_return(status: 503)
        lookup.("14").to_return(body: { waking: nil, image: nil }.to_json)

        out, err, exit_error, report = run_backfill

        assert report.handled?
        assert_equal({ computer_id: computer.id, conversation_id: @branch.id },
          report.context.slice(:computer_id, :conversation_id))
        assert_not exit_error.success?
        assert_equal "Sprite images recorded: 1. No image on record: 1. The sidecar could not answer: 1.", out.chomp
        assert_match(/1 Sprite went unanswered/, err)

        assert_equal CURRENT, @conversation.reload.sprite_image, "remade since it was recorded"
        assert_nil @branch.reload.sprite_image
        assert_not_requested :get, "#{SIDECAR}/v1/conversations/21/computer", query: hash_including({})
      end
    end
  end

  private
    def run_backfill
      Rails.application.load_tasks unless Rake::Task.task_defined?("computers:images")
      exit_error = nil
      out, err = nil
      report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
        out, err = capture_io do
          exit_error = assert_raises(SystemExit) { Rake::Task["computers:images"].execute }
        end
      end
      [ out, err, exit_error, report ]
    end
end
