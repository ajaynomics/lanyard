require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class GoogleAccountStartModelTest < ActiveSupport::TestCase
  include AgentTestHelper

  INSTANCE_APP = { google: { client_id: "synthetic-instance-id", client_secret: "synthetic-instance-secret" } }.freeze
  # The approved words, with and without the install's support address.
  SUPPORT = "help@office.example"
  WITH_SUPPORT = "Google sign-in links can’t be made right now. Try again later. If it still fails, write to help@office.example."
  WITHOUT_SUPPORT = "Google sign-in links can’t be made right now. Try again later."

  setup do
    @owner = create_user(name: "GoogleStartOwner", email: "start-owner@example.test")
    @connector = @owner.personal_workspace.mcp_servers.create!(user: @owner, name: "gmail_start", enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", conversation: @owner.agents.sole.conversation,
      oauth_scope: "https://www.googleapis.com/auth/gmail.modify", oauth_app: "google")
  end

  # Slice 2 finding #1: an app it can't read (here, this
  # instance's Google app unset) offers no link, and the owner is told so.
  test "a Google app that can't be read offers no link, and says it is unavailable to the owner, quietly on each render" do
    with_setting(:connectors, :apps, INSTANCE_APP) do
      assert GoogleAccountStart.may_issue?(@connector, by: @owner), "with the app readable, the link is offered"
      assert_not GoogleAccountStart.unavailable_to?(@connector, by: @owner)
    end

    with_setting(:connectors, :apps, {}) do
      assert_no_error_reported do
        assert_not GoogleAccountStart.may_issue?(@connector, by: @owner)
        assert GoogleAccountStart.unavailable_to?(@connector, by: @owner)
      end
      outsider = create_user(name: "GoogleStartOutsider", email: "start-outsider@example.test")
      assert_not GoogleAccountStart.unavailable_to?(@connector, by: outsider), "only someone who could issue the link is told"
    end
  end

  test "issuing on an app that can't be read raises Unavailable and reports it once, by class name only" do
    with_setting(:connectors, :apps, {}) do
      report = assert_error_reported(RuntimeError) do
        error = with_setting(:app, :support_address, SUPPORT) do
          assert_raises(GoogleAccountStart::Unavailable) do
            GoogleAccountStart.issue!(@connector, by: @owner, issued_email: @owner.email, expected_email: "mailbox@example.test")
          end
        end
        assert_equal WITH_SUPPORT, error.message
      end
      assert report.handled
      assert_equal "Google start link: the Google app couldn't be read (McpServer::Unreachable)", report.error.message
      assert_equal({ mcp_server_id: @connector.id }, report.context.except(:rails, :job))
      assert_equal 0, GoogleAccountStart.count
    end
  end

  test "the words name the install's support address only where it has one" do
    with_setting(:app, :support_address, SUPPORT) { assert_equal WITH_SUPPORT, GoogleAccountStart.unavailable_message }
    with_setting(:app, :support_address, Conversation::AnswerBack::NO_SUPPORT_ADDRESS) do
      assert_equal WITHOUT_SUPPORT, GoogleAccountStart.unavailable_message
      assert_equal WITHOUT_SUPPORT, GoogleAccountStart::Unavailable.new.message
    end
    with_setting(:app, :support_address, nil) { assert_equal WITHOUT_SUPPORT, GoogleAccountStart.unavailable_message }
  end

  test "someone who couldn't issue the link still gets not found, never the app's state" do
    outsider = create_user(name: "GoogleStartStranger", email: "start-stranger@example.test")
    with_setting(:connectors, :apps, {}) do
      assert_no_error_reported do
        assert_raises(ActiveRecord::RecordNotFound) do
          GoogleAccountStart.issue!(@connector, by: outsider, issued_email: outsider.email, expected_email: "mailbox@example.test")
        end
      end
    end
  end
end
