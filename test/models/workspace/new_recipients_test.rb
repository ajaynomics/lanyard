require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The one check that sends the owner's own ask for someone new to a card
# (Workspace::ApprovalPolicy#allows?), for each tool that names whom it reaches.
class Workspace::NewRecipientsTest < ActiveSupport::TestCase
  include AgentTestHelper

  ROBIN = "robin@example.net"
  ROBINS_CELL = "4165550199"
  CALLS = {
    "send_email" => { "to" => [ ROBIN ], "subject" => "Friday", "body" => "Friday works." },
    "send_text" => { "to" => ROBINS_CELL, "body" => "Friday works." },
    "place_call" => { "number" => "+1#{ROBINS_CELL}", "purpose" => "Say Friday works." },
    "calendar_save_event" => { "list" => "calendar", "title" => "Lunch", "start" => "2027-03-12T12:00", "invite" => [ ROBIN ] }
  }.freeze

  setup do
    install_sidecar_settings
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return(status: 202, body: { id: 1, status: "placed" }.to_json)
    @app = Rails.application.config.x.app
    @since, @app[:new_recipients_ask_since] = @app[:new_recipients_ask_since], 1.hour.ago.iso8601
    @owner = create_user(name: "Mara")
    @agent = @owner.agents.sole
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    texted_before(@agent, ROBINS_CELL) # a text to someone who never texted asks each time, whatever this check says
    @conversation.submit("Tell Robin that Friday works", request_id: "app-1", author: @owner, typed: true)
  end

  teardown do
    @app[:new_recipients_ask_since] = @since
    remove_sidecar_settings
  end

  CALLS.each do |tool, arguments|
    test "#{tool}: someone new gets a card though she asked, and someone she has said yes to doesn't" do
      assert_not allowed?(tool, arguments), "new"

      made(tool, arguments).create_approval!(decision: "deny", decided_by: @owner)
      assert_not allowed?(tool, arguments), "her no"

      made(tool, arguments).create_approval!(decision: "approve", decided_by: @owner)
      assert allowed?(tool, arguments), "her yes"
    end

    test "#{tool}: with no time set, her own ask is enough, as before" do
      with_setting(:app, :new_recipients_ask_since, nil) { assert allowed?(tool, arguments) }
    end
  end

  test "an event that invites nobody has no one new" do
    assert_nil tool("calendar_save_event", CALLS["calendar_save_event"].except("invite")).asks
  end

  test "her own confirmed cell is no one new" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6475550157", confirmed_at: Time.current)

    assert allowed?("place_call", CALLS["place_call"].merge("number" => "+16475550157"))
  end

  test "moving the time back asks the people who signed up since then, and nobody earlier" do
    @owner.update_columns(created_at: 1.day.ago)
    assert allowed?("send_email", CALLS["send_email"])

    with_setting(:app, :new_recipients_ask_since, 2.days.ago.iso8601) { assert_not allowed?("send_email", CALLS["send_email"]) }
  end

  test "her assistant is told the address she signed up with, and with no time set or for someone from before, not a character changes" do
    told = "\n\nYour owner’s email address, the one they signed up with, is #{@owner.email}."
    now = instructions
    assert now.end_with?(told), now.last(200)

    without = with_setting(:app, :new_recipients_ask_since, nil) { instructions }
    assert_equal now.delete_suffix(told), without
    @owner.update_columns(created_at: 1.day.ago)
    assert_equal without, instructions
  end

  private
    def instructions = @agent.reload.definition([])[:instructions]

    def allowed?(tool, arguments) = @agent.reload.allows?(tool(tool, arguments))

    def tool(name, arguments) = Tool::Catalog.built_in(name).new(made(name, arguments))

    def made(tool, arguments)
      @conversation.reload.invocations.create!(task_id: "7", call_id: "c#{@calls = @calls.to_i + 1}", tool_name: tool, arguments:, digest: "d")
    end
end
