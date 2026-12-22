require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class GoogleAccountStartTextTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  test "only the signed-in issuer can text the same outside link to their workspace number" do
    person = create_user
    owner = create_user(name: "Workspace Owner", email: "owner@example.com")
    workspace = Workspace.create!(name: "Text link workspace", voipms_vault_entry: "Synthetic carrier account")
    workspace.memberships.create!(user: owner, role: :owner, phone_number: "4165550101")
    membership = workspace.memberships.create!(user: person, role: :member, phone_number: "4165550102")
    person.personal_workspace.memberships.find_by!(user: person).update!(phone_number: "4165550103")
    agent = person.start_agent("Sender", workspace: workspace)
    sender = "4165550104"
    agent.update!(phone_number: sender)
    conversation = agent.conversation
    connector = workspace.mcp_servers.create!(user: person, name: "outside_gmail", conversation: conversation, enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_client: { "client_id" => "synthetic-client", "client_secret" => "synthetic-client-secret" })
    path = connector_google_account_start_path(connector)
    expected = "mailbox@example.com"
    text = { expected_email: expected, delivery: "text" }
    carrier = DurableAssistants::Voipms
    original = carrier.method(:send_text)
    sends = []
    failure = nil
    carrier.define_singleton_method(:send_text) do |**fields|
      sends << fields
      raise failure if failure
      123
    end

    sign_in_via_ajent(subject: person.oidc_sub, email: person.email, name: person.name)
    open_session.post path, params: text
    assert_empty sends

    post "#{path}?delivery=text", params: { expected_email: expected }
    assert_response :created
    assert_empty sends

    post path, params: text.merge(expected_email: "not-an-email")
    assert_response :unprocessable_content
    assert_empty sends

    post path, params: text
    assert_response :created
    assert_equal 1, sends.size
    link = css_select("#google-account-start-link").sole["value"]
    uri = URI(link)
    assert_equal "http://localhost/google_account_start", uri.to_s.split("#").first
    assert_match GoogleAccountStart::TOKEN, uri.fragment
    attempt = connector.google_account_starts.sole
    assert_equal GoogleAccountStart.digest("start", uri.fragment), attempt.token_digest
    assert_equal person, attempt.issued_by
    assert attempt.matches?(expected)
    assert_equal({ from: sender, to: membership.phone_number, body: link, account: workspace.voipms_account(as: agent) }, sends.sole)
    assert_select "p", "Text sent to your number on file."
    assert_equal "no-store", response.headers["Cache-Control"]

    get conversation_connectors_path(conversation)
    assert_select "form[action='#{path}'][method='post'] button[name=delivery][value=text]", "Text me this link"

    other = person.start_agent("Other sender", workspace: workspace)
    membership.update!(sole_contact: other)
    post path, params: text
    assert_response :unprocessable_content
    membership.update!(sole_contact: nil, phone_number: "0000000000")
    post path, params: text
    assert_response :unprocessable_content
    membership.update!(phone_number: "4165550102")
    workspace.update!(voipms_vault_entry: nil)
    post path, params: text
    assert_response :unprocessable_content
    assert_equal 1, sends.size

    workspace.update!(voipms_vault_entry: "Synthetic carrier account")
    failure = carrier::Error.new("synthetic private carrier detail")
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    previous = [ Rails.logger, ActionController::Base.logger, ActiveRecord::Base.logger ]
    Rails.logger = ActionController::Base.logger = ActiveRecord::Base.logger = logger
    report = assert_error_reported(RuntimeError) { post path, params: text }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Voipms::Error"
    assert_equal connector.id, report.context[:mcp_server_id]
    assert_response :service_unavailable
    assert_select "p", "We couldn’t confirm the text was sent. Check your phone before trying again."
    assert_not_includes response.body, failure.message
    assert_equal 2, sends.size
    [ sender, membership.phone_number, expected, sends.last.fetch(:body), failure.message ].each do |private_value|
      assert_not_includes output.string, private_value
      assert_not_includes report.inspect, private_value
    end
  ensure
    carrier.define_singleton_method(:send_text, original) if original
    Rails.logger, ActionController::Base.logger, ActiveRecord::Base.logger = previous if previous
  end
  # 10DLC: a cell given with the texting box unticked is texted only its code and answers (Agent#text); the link stays to copy.
  test "to a cell whose texting box wasn't ticked, the link isn't texted and stays to copy" do
    person = create_user
    workspace = Workspace.create!(name: "Text link workspace", voipms_vault_entry: "Synthetic carrier account")
    workspace.memberships.create!(user: person, role: :owner, phone_number: "4165550102")
    agent = person.start_agent("Sender", workspace: workspace)
    agent.update!(phone_number: "4165550104")
    ApprovalPhone.create!(user: person, agent: agent, number: "4165550102", confirmed_at: Time.current)
    connector = workspace.mcp_servers.create!(user: person, name: "outside_gmail", conversation: agent.conversation, enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_client: { "client_id" => "synthetic-client", "client_secret" => "synthetic-client-secret" })
    carrier, sends = DurableAssistants::Voipms, []
    original = carrier.method(:send_text)
    carrier.define_singleton_method(:send_text) { |**fields| sends << fields and 123 }

    sign_in_via_ajent(subject: person.oidc_sub, email: person.email, name: person.name)
    post connector_google_account_start_path(connector), params: { expected_email: "mailbox@example.com", delivery: "text" }
    assert_response :unprocessable_content
    assert_select "p", "Texting is not available for this link. You can copy it below."
    assert css_select("#google-account-start-link").sole["value"].present?
    assert_empty sends
  ensure
    carrier.define_singleton_method(:send_text, original) if original
  end

  test "an assistant who can't text offers no Text me this link, only the link to copy" do
    person = create_user
    owner = create_user(name: "Workspace Owner", email: "owner@example.com")
    workspace = Workspace.create!(name: "No carrier workspace")
    workspace.memberships.create!(user: owner, role: :owner, phone_number: "4165550101")
    workspace.memberships.create!(user: person, role: :member, phone_number: "4165550102")
    agent = person.start_agent("Sender", workspace: workspace)
    agent.update!(phone_number: "4165550104")
    assert_not agent.texts?, "no voip.ms account, on the install or the workspace"
    conversation = agent.conversation
    connector = workspace.mcp_servers.create!(user: person, name: "outside_gmail", conversation: conversation, enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_client: { "client_id" => "synthetic-client", "client_secret" => "synthetic-client-secret" })
    path = connector_google_account_start_path(connector)

    sign_in_via_ajent(subject: person.oidc_sub, email: person.email, name: person.name)
    get conversation_connectors_path(conversation)

    assert_select "form[action='#{path}'][method='post'] input[type=submit][value=?]", "Create Google sign-in link"
    assert_select "button[name=delivery][value=text]", count: 0
  end

  # The button and the controller (text_link) keep one rule, the workspace's own voip.ms account.
  test "an assistant who texts by Telnyx, or on the install's voip.ms, but not on her workspace's own account, offers no Text me this link" do
    person = create_user
    owner = create_user(name: "Workspace Owner", email: "owner@example.com")
    workspace = Workspace.create!(name: "Install carrier workspace")
    workspace.memberships.create!(user: owner, role: :owner, phone_number: "4165550101")
    workspace.memberships.create!(user: person, role: :member, phone_number: "4165550102")
    agent = person.start_agent("Sender", workspace: workspace)
    agent.update!(phone_number: "4165550104")
    conversation = agent.conversation
    connector = workspace.mcp_servers.create!(user: person, name: "outside_gmail", conversation: conversation, enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", oauth_scope: "https://www.googleapis.com/auth/gmail.modify",
      oauth_client: { "client_id" => "synthetic-client", "client_secret" => "synthetic-client-secret" })
    path = connector_google_account_start_path(connector)
    sign_in_via_ajent(subject: person.oidc_sub, email: person.email, name: person.name)

    with_setting(:telnyx, :api_key, "SyntheticTelnyxKeyForTests") do
      with_setting(:telnyx, :pool, [ "4165550104" ]) do
        assert agent.texts?, "she texts by Telnyx"
        get conversation_connectors_path(conversation)
        assert_select "form[action='#{path}'][method='post'] input[type=submit][value=?]", "Create Google sign-in link"
        assert_select "button[name=delivery][value=text]", count: 0
      end
    end

    with_setting(:voipms, :username, "texts@example.com") do
      with_setting(:voipms, :password, "synthetic-api-password") do
        assert agent.texts?, "she texts on the install's voip.ms"
        get conversation_connectors_path(conversation)
        assert_select "button[name=delivery][value=text]", count: 0
      end
    end
  end
end
