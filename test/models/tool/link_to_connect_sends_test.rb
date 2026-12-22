require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# The agent's connect link goes to her owner alone, sent by the app: to the
# owner's confirmed phone, else their email. The model hears only where it
# went, never the link, so it can't pass the link to anyone else.
class Tool::LinkToConnectSendsTest < ActiveSupport::TestCase
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper
  include ActionMailer::TestHelper

  setup do
    install_voipms_settings
    install_email_settings
    @owner = create_user(name: "Maya")
    @agent = @owner.agents.sole
    @agent.update!(phone_number: "+1 (647) 555-0123")
    @conversation = create_conversation(@agent)
    @forms = stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_email_settings
  end

  test "to the owner's confirmed phone, and the model hears only that" do
    @owner.create_approval_phone!(agent: @agent, number: "4165550188", confirmed_at: Time.current, texts_agreed_at: Time.current)

    result = connect_link("notion")

    assert_equal "Sent the link to your phone", result[:sent]
    assert_no_link result
    assert_equal [ "4165550188" ], @forms.select { it["method"] == "sendSMS" }.map { it["dst"] }
    assert_match %r{/connect/notion/}, texts_in(@forms).join
    assert_enqueued_emails 0
  end

  test "to the owner's email when her confirmed phone agreed to no texts" do
    @owner.create_approval_phone!(agent: @agent, number: "4165550188", confirmed_at: Time.current)

    result = nil
    assert_enqueued_emails(1) { result = connect_link("notion") }
    assert_equal "Sent the link to your email", result[:sent]
    assert_empty texts_in(@forms)
  end

  test "to the owner's email when they have no confirmed phone, and the model hears only that" do
    @owner.create_approval_phone!(agent: @agent, number: "4165550188", confirmed_at: nil)

    result = nil
    assert_enqueued_emails(1) { result = connect_link("notion") }

    assert_equal "Sent the link to your email", result[:sent]
    assert_no_link result
    assert_empty texts_in(@forms)
    perform_enqueued_jobs
    mail = ActionMailer::Base.deliveries.last
    assert_equal [ @owner.email ], mail.to
    assert_empty Array(mail.cc), "to the owner alone"
    assert_empty Array(mail.bcc), "to the owner alone"
    assert_equal [ Mail::Address.new(DurableAssistants.config(:app, :mailer_from)).address ], mail.from, "from the install"
    assert_not_includes mail.from, @agent.email_address
    assert_match %r{/connect/notion/}, mail.body.encoded
  end

  test "by email when the owner's phone has texted STOP to her" do
    @owner.create_approval_phone!(agent: @agent, number: "4165550188", confirmed_at: Time.current, texts_agreed_at: Time.current)
    @agent.stop_texts("4165550188")

    assert_enqueued_emails(1) { assert_equal "Sent the link to your email", connect_link("notion")[:sent] }
    assert_empty texts_in(@forms)
  end

  test "by email when the owner's phone may reach only another agent here" do
    @owner.create_approval_phone!(agent: @agent, number: "4165550188", confirmed_at: Time.current, texts_agreed_at: Time.current)
    other = @agent.workspace.agents.create!(user: @owner, name: "Other", instructions: "x", model: @agent.model)
    @agent.workspace.memberships.find_by!(user: @owner).update!(sole_contact: other, phone_number: "4165550188")

    assert_enqueued_emails(1) { assert_equal "Sent the link to your email", connect_link("notion")[:sent] }
    assert_empty texts_in(@forms)
  end

  test "never to a member who isn't the owner" do
    bob = create_user(name: "Bob")
    @agent.workspace.memberships.create!(user: bob, role: "member")
    bob.create_approval_phone!(agent: @agent, number: "4165550199", confirmed_at: Time.current, texts_agreed_at: Time.current)

    connect_link("notion")

    assert_not_includes @forms.map { it["dst"] }, "4165550199"
    perform_enqueued_jobs
    assert ActionMailer::Base.deliveries.flat_map(&:to).all?(@owner.email)
  end

  private
    def connect_link(service)
      Tool::LinkToConnect.new(Struct.new(:conversation, :agent, :user, :call_arguments).new(@conversation, @agent, @owner, { "service" => service }))
        .call(service: service)
    end

    def assert_no_link(result)
      assert_no_match %r{/connect/|https?://}, result.to_json
      assert_nil result[:link]
    end
end
