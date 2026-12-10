require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Every text that carries a link, as it is sent on a short host, through voip.ms as it really is
# (VoipmsTestHelper.too_long?): the whole link in one part, and no part over one SMS. A link cut across
# parts, or a part voip.ms refuses, reaches the phone as a line that ends at its colon.
class LinkTextsTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_voipms_settings
    @owner = create_user(name: "Maya")
    @agent = @owner.agents.sole
    @agent.update!(phone_number: "+1 (647) 555-0123")
    @conversation = create_conversation(@agent)
    @forms = stub_voipms
  end
  teardown { remove_voipms_settings }

  test "a connect link the agent texts herself, or in her answer back, goes whole in one part" do
    on_short_host do
      link = with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }) do
        tool(Tool::LinkToConnect, "service" => "gmail").call(service: "gmail").fetch(:link)
      end
      texted_whole link, "Sorry for the wait, Maya. Here’s your Gmail link. It opens only for you and lasts 3 days: #{link}", reply: true
    end
  end

  test "a screen link answered back goes whole in one part, after its line" do
    on_short_host do
      link = tool(Tool::ScreenLink).call.fetch(:link)
      texted_whole link, [ Conversation::AnswerBack.screen_line, link ], reply: true
    end
  end

  test "a Google account start texted to the person goes whole in one part" do
    connector = @owner.personal_workspace.mcp_servers.create!(user: @owner, name: "gmail_text", enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", conversation: @agent.conversation,
      oauth_scope: "https://www.googleapis.com/auth/gmail.readonly",
      oauth_client: { "client_id" => "synthetic", "client_secret" => "synthetic" })
    on_short_host do
      link = GoogleAccountStart.url(connector, by: @owner, issued_email: @owner.email, expected_email: "mailbox@example.com")
      texted_whole link, link
    end
  end

  private
    def on_short_host(&) = with_setting(:app, :url, "https://x.test", &)

    def tool(klass, arguments = {})
      @agent.create_computer!(provider: "sprites", state: "on") if klass == Tool::ScreenLink && !@agent.computer
      klass.new(Struct.new(:conversation, :agent, :user, :call_arguments).new(@conversation, @agent, @owner, arguments))
    end

    def texted_whole(link, body, reply: false)
      @agent.text(to: "4165550199", body: body, reply: reply)
      parts = texts_in(@forms)
      assert parts.one? { it.include?(link) }, "the link whole in one part: #{parts.map(&:length)}"
      assert parts.all? { it.length <= 160 }, parts.map(&:length).inspect
    end
end
