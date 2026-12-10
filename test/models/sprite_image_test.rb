require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Each conversation's Sprite runs the image the Sprites platform made it from
# (Conversation#sprite_image); the computer is judged by those, not by the
# image it was made with (docs/computers.md, "An older image").
class SpriteImageTest < ActiveSupport::TestCase
  include AgentTestHelper

  OLD = "registry.example/acme/assistants-agent:1111111".freeze
  FLOOR = "registry.example/acme/assistants-agent:2222222".freeze
  CURRENT = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    @agent = create_user(name: "Maya", email: "member@example.com").agents.sole
    @conversation = create_conversation(@agent)
    @branch = @agent.conversations.create!(parent: @conversation, root: @conversation, request_id: "branch", durable_id: "13")
  end

  teardown { remove_sidecar_settings }

  test "the floor judges the images the computer's Sprites run, not the one it was made with" do
    computer = @agent.create_computer!(provider: "sprites", state: "on").tap { it.update_column(:image, nil) }
    with_floor do
      assert computer.older_image?, "nothing reported: the image it was made with"
      @conversation.record_sprite_image(CURRENT)
      assert_not computer.older_image?

      @branch.record_sprite_image(OLD)
      assert computer.older_image?, "one Sprite below the floor is enough"
      @branch.record_sprite_image(FLOOR)
      assert_not computer.older_image?, "remade"
    end
  end

  test "a computer marked to keep its image is never older, whatever its Sprites report; unmarked, the same one is" do
    computer = @agent.create_computer!(provider: "sprites", state: "on").tap { it.update_column(:image, CURRENT) }
    @branch.record_sprite_image(OLD)
    with_floor do
      assert computer.older_image?, "unmarked, one Sprite below the floor is enough"
      computer.update!(keep_image: true)
      assert_not computer.older_image?, "the mark wins over any Sprite's image"
    end
  end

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

        assert_equal "Sprite images recorded: 1. No image on record: 1. The sidecar could not answer: 1.", run_backfill

        assert_equal CURRENT, @conversation.reload.sprite_image, "remade since it was recorded"
        assert_nil @branch.reload.sprite_image
        assert_not_requested :get, "#{SIDECAR}/v1/conversations/21/computer", query: hash_including({})
      end
    end
  end

  private
    def with_floor(&block)
      with_setting(:pi_durable, :computer_image, CURRENT) do
        with_setting(:pi_durable, :computer_image_floor, [ FLOOR ], &block)
      end
    end

    def run_backfill
      Rails.application.load_tasks unless Rake::Task.task_defined?("computers:images")
      capture_io { Rake::Task["computers:images"].execute }.first.chomp
    end
end
