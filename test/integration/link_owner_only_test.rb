require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A link an assistant sends her owner (Tool::LinkToConnect, Tool::ScreenLink),
# opened by someone signed in who isn't her owner: the approved words say whose it
# is and whom they are signed in as, not that it expired or isn't on file. A
# link that lapsed or was changed still says it expired, or isn't found. Once
# they sign out and the owner signs in, the same link still works.
class LinkOwnerOnlyTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  SAM = { subject: "sub-sam", email: "sam@example.com", name: "Sam" }.freeze
  ROBIN = { email: "robin@example.com", name: "Robin" }.freeze
  OWNER_ONLY = "This link is for the assistant’s owner".freeze
  SIGNED_IN_AS = "You’re signed in as sam@example.com. To use it, sign out and sign in as the owner, or ask the owner to open it.".freeze
  EXPIRED = "This link has expired".freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{\A#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent(**ROBIN)
    claim_username("robin")
    @robin = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = name_agent(@robin.agents.sole, "Juniper")
    @agent.workspace.update!(self_serve: true)
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
    create_user(name: "Sam")
  end

  teardown do
    travel_back
    remove_sidecar_settings
  end

  test "signed in as someone else, her connect link says it is for her owner; signed out and in as the owner, it opens within its 3 days" do
    with_google_app do
      path = connect_link
      sign_in_via_ajent(**SAM)
      with_setting(:app, :name, "Example") { get path }
      assert_owner_only

      delete sign_out_path
      travel Tool::LinkToConnect::LASTS - 1.minute
      sign_in_via_ajent(**ROBIN)
      get path
      assert_response :success
      assert_select "h1", "Connect Notion"
    end
  end

  test "signed in as someone else, her screen link says the same; signed out and in as the owner, it opens within its 10 minutes" do
    path = screen_link
    sign_in_via_ajent(**SAM)
    with_setting(:app, :name, "Example") { get path }
    assert_owner_only

    delete sign_out_path
    travel Tool::ScreenLink::LASTS - 1.minute
    sign_in_via_ajent(**ROBIN)
    get path
    assert_redirected_to conversation_screen_path(@conversation)
  end

  test "signed out, either link asks for a sign-in first" do
    paths = [ with_google_app { connect_link }, screen_link ]
    reset!
    paths.each do |path|
      get path
      assert_redirected_to sign_in_path
    end
  end

  test "a lapsed, changed or other service's connect link still says it has expired, to someone else and to her owner" do
    with_google_app do
      path = connect_link
      sign_in_via_ajent(**SAM)
      [ tampered(path), path.sub("/notion/", "/calendar/") ].each do |changed|
        get changed
        assert_expired
      end

      travel Tool::LinkToConnect::LASTS + 1.minute
      get path
      assert_expired
      sign_in_via_ajent(**ROBIN)
      get path
      assert_expired
    end
  end

  test "a lapsed or changed screen link is still not found, to someone else and to her owner, and never says whose it is" do
    path = screen_link
    sign_in_via_ajent(**SAM)
    get tampered(path)
    assert_screen_not_found

    travel Tool::ScreenLink::LASTS + 1.second
    get path
    assert_screen_not_found
    sign_in_via_ajent(**ROBIN)
    get path
    assert_screen_not_found
  end

  private
    # The app sends her owner the link itself (Tool::LinkToConnect); the path it opens.
    # Gmail, Calendar and Drive open with no sign-in instead (GoogleLinkConnectsThreadTest).
    def connect_link = URI(Tool::LinkToConnect.link(@conversation.agent, "notion")).path

    # Bare, as a text autolinks it.
    def screen_link = URI("https://#{her_link("screen_link", {})}").path

    # Her call, as the sidecar makes it, and the link it gives her.
    def her_link(tool, arguments)
      call_id = "toolu_#{tool}_#{@conversation.invocations.count + 1}"
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments,
        digest: payload[:digest]).deep_stringify_keys.dig("result", "link").tap { assert it, "she got a link from #{tool}" }
    end

    def tampered(path) = path.sub(/.\z/) { it == "a" ? "b" : "a" }

    def with_google_app(&)
      with_setting(:connectors, :apps, { google: { client_id: "instance-id", client_secret: "instance-secret" } }, &)
    end

    # The approved words: whose it is and whom they are signed in as, with a way to sign out, naming neither her nor her owner.
    def assert_owner_only
      assert_response :not_found
      assert_select "title", "Owner only · Example"
      assert_select "h1", OWNER_ONLY
      assert_equal SIGNED_IN_AS, css_select("h1 + [role=status]").sole.text.squish
      assert_select "h1 + [role=status] form[action=?] input[name=_method][value=delete]", sign_out_path
      assert_select "h1 + [role=status] form[action=?] button", sign_out_path, text: "sign out"
      [ EXPIRED, "Juniper", "Robin", ROBIN[:email] ].each { assert_not_includes response.body, it }
    end

    def assert_expired
      assert_response :not_found
      assert_select "h1", EXPIRED
      assert_not_includes response.body, OWNER_ONLY
    end

    def assert_screen_not_found
      assert_response :not_found
      assert_not_includes response.body, OWNER_ONLY
    end
end
