require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The welcome email's connect link starts Google's sign-in, not a page of the app. In a self-serve workspace the
# welcome email's connect line links her signed connect link (/connect/google/<token>), which starts Google's
# sign-in for her Gmail with no sign-in to the app, never her conversation.
class WelcomeMailerConnectTest < ActionMailer::TestCase
  include AgentTestHelper

  setup do
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = @user.agents.sole
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
  end

  teardown { Rails.application.config.x.connectors = @connectors }

  test "the welcome's connect link is no link to her conversation, and opens the connect page for her Gmail" do
    body = WelcomeMailer.welcome(@user, @agent.reload).body.to_s

    assert_no_match %r{/conversations/}, body, "the welcome links no page of the app"
    link = body[/connect your Gmail[^\n]*\n(\S+)/, 1]
    assert link, "the line to connect them is followed by its link"
    assert_equal URI(DurableAssistants.config(:app, :url).to_s).host, URI(link).host
    assert_match %r{\A/connect/google/[^/]+\z}, URI(link).path, "her signed link to connect Google"
  end

  test "outside self-serve, the welcome's connect link is her assistant's thread at her username and its handle" do
    @agent.workspace.update!(self_serve: false)
    @user.update!(username: "robin")

    link = connect_link(WelcomeMailer.welcome(@user, @agent.reload))

    assert_equal @agent.workspace.brand.url_options.fetch(:host, WelcomeMailer.default_url_options[:host]), URI(link).host, "on her workspace's address"
    assert_equal "/robin/#{@agent.handle}", URI(link).path
  end

  test "outside self-serve, with no username yet, the link is the thread's own conversation address" do
    @agent.workspace.update!(self_serve: false)
    assert_nil @user.reload.username

    link = connect_link(WelcomeMailer.welcome(@user, @agent.reload))

    assert_equal "/conversations/#{@agent.conversation.id}", URI(link).path
  end

  test "her signed Gmail link is the same whether or not she has a username" do
    # The signed link carries the time it was made: both made in the same instant, as one welcome is.
    freeze_time
    without = connect_link(WelcomeMailer.welcome(@user, @agent.reload), "connect your Gmail so")
    @user.update!(username: "robin")
    with = connect_link(WelcomeMailer.welcome(@user.reload, @agent.reload), "connect your Gmail so")

    assert_match %r{\A/connect/google/[^/]+\z}, URI(with).path
    assert_equal URI(without).path, URI(with).path
  end

  test "an invalid owner address reports and omits the Google sign-in link instead of failing silently" do
    @agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: @user, workspace: @agent.workspace, name: "gmail", enabled: false)
    @user.update_column(:email, "not-an-email")

    report = assert_error_reported(GoogleAccountStart::InvalidAddress) do
      @body = WelcomeMailer.welcome(@user.reload, @agent.reload).body.to_s
    end

    assert report.handled
    assert_equal @agent.id, report.context[:agent_id]
    assert_no_match(/sign in with Google/, @body)
  end

  private
    # The welcome is text alone, with no HTML part: the link on the line after its words.
    def connect_link(mail, words = "connect your Gmail and calendar")
      assert_not mail.html_part, "the welcome has no HTML part"
      mail.body.to_s[/#{words}[^\n]*\n(\S+)/, 1].tap { assert it, "the line to connect is followed by its link" }
    end
end
