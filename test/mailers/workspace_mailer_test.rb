require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

class WorkspaceMailerTest < ActionMailer::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include PassboltTestHelper

  SERVER = "mail.field.example.test"

  setup do
    install_email_settings
    install_fake_passbolt(name: "Field mail", uri: SERVER)
    @owner = create_user(name: "Alice", email: "alice@example.test")
    @field = Workspace.make(name: "Field", owner: @owner)
    @field.create_mail_domain!(domain: "field.example.test", smtp_host: SERVER, vault_entry: "Field mail")
    @plain = Workspace.make(name: "Club", owner: @owner)
  end

  teardown do
    remove_fake_passbolt
    remove_email_settings
  end

  test "onboarding_nudge uses the workspace's mail domain when set and the install's sender otherwise" do
    mail = WorkspaceMailer.onboarding_nudge(@field, subject: "Checking in", body: "Say hello.").deliver_now
    assert_equal [ @owner.email ], mail.to
    assert_equal [ "#{install_sender.local}@field.example.test" ], mail.from
    assert_equal "Checking in", mail.subject
    assert_equal "Say hello.\n", mail.body.to_s
    assert_equal SERVER, mail.delivery_method.settings[:address]
    assert_equal "maya", mail.delivery_method.settings[:user_name]

    fallback = WorkspaceMailer.onboarding_nudge(@plain, subject: "Checking in", body: "Say hello.").deliver_now
    assert_equal [ @owner.email ], fallback.to
    assert_equal [ install_sender.address ], fallback.from
    assert_equal "Say hello.\n", fallback.body.to_s
    assert_nil fallback.delivery_method.settings[:user_name]
  end

  test "connect_link uses the workspace's mail domain when set and the install's sender otherwise" do
    url = "https://app.example.test/connect/notion/token-1"

    mail = WorkspaceMailer.connect_link(@field, url, subject: "Connect Notion").deliver_now
    assert_equal [ @owner.email ], mail.to
    assert_equal [ "#{install_sender.local}@field.example.test" ], mail.from
    assert_equal "Connect Notion", mail.subject
    assert_equal "#{url}\n", mail.body.to_s
    assert_equal SERVER, mail.delivery_method.settings[:address]
    assert_equal "maya", mail.delivery_method.settings[:user_name]

    fallback = WorkspaceMailer.connect_link(@plain, url, subject: "Connect Notion").deliver_now
    assert_equal [ @owner.email ], fallback.to
    assert_equal [ install_sender.address ], fallback.from
    assert_equal "#{url}\n", fallback.body.to_s
    assert_nil fallback.delivery_method.settings[:user_name]
  end

  private
    def install_sender = Mail::Address.new(DurableAssistants.config(:app, :mailer_from))
end
