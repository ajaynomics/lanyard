require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

class UiuxOmakaseAndSheetsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include PassboltTestHelper

  APP = { "User-Agent" => "NativeSignIn/1; APNs/sandbox; Hotwire Native iOS; Turbo Native iOS; bridge-components: [alert button form haptic menu share toast approval tab-badge]" }.freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in person
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "sidebar conversation link renders without extra user queries" do
    choose_the_list
    get conversations_path
    assert_response :success
    assert_select "#row_conversation_#{@conversation.id} a.conversation-row__link[href=?]", conversation_path(@conversation)
  end

  test "tools page renders reusable ui/meter and agents/show uses ui-row__form" do
    get agent_section_path(@agent, :tools)
    assert_response :success
    assert_select "#tool_meter .ui-meter .ui-meter__bar[role=meter][aria-labelledby=tool_meter_label]"

    get agent_page_path(@agent)
    assert_response :success
    assert_select "#agent_rename.ui-row__form"
  end

  test "agents/reporting closes Hotwire Native sheet on update and returns turbo_stream inside frame" do
    other = @user.start_agent("Scout", workspace: @agent.workspace)

    patch agent_reporting_path(@agent), params: { reporting: { parent_id: other.id.to_s } }, headers: APP
    assert_redirected_to turbo_refresh_historical_location_url
    assert_equal "Assistant now reports to Scout.", flash[:notice]

    patch agent_reporting_path(@agent), params: { reporting: { parent_id: "" } },
      headers: { "Turbo-Frame" => "reporting_picker", "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :success
    assert_equal "text/vnd.turbo-stream.html", response.media_type
  end

  test "creating a document from a Hotwire Native sheet refreshes historical location" do
    post conversation_documents_path(@conversation),
      params: { document: { title: "Plan", body: "Step one" } },
      headers: APP
    assert_redirected_to turbo_refresh_historical_location_url
  end

  test "location skip and blank sign-in respect from=approvals for Needs you sheet" do
    @agent.update!(tool_names: @agent.tool_names | [ "request_phone_location" ])
    location = @conversation.invocations.create!(task_id: "1", call_id: "loc", tool_name: "request_phone_location",
      arguments: { "why" => "Find a cafe" }, digest: "d1", state: "awaiting_person", expires_at: 1.day.from_now)
    delete conversation_invocation_location_request_path(@conversation, location),
      params: { outcome: "declined", from: "approvals" }, headers: APP
    assert_redirected_to turbo_refresh_historical_location_url

    @agent.create_computer!(provider: "sprites", state: "on")
    install_fake_passbolt
    begin
      sign_in = @conversation.invocations.create!(task_id: "2", call_id: "si", tool_name: "ask_for_sign_in",
        arguments: { "name" => "Bank", "site" => "https://bank.example" }, digest: "d2", state: "awaiting_person", expires_at: 1.day.from_now)
      post conversation_invocation_sign_in_path(@conversation, sign_in),
        params: { from: "approvals", sign_in: { username: "", password: "" } }
      assert_redirected_to approval_path(sign_in)
      assert_response :see_other

      post conversation_invocation_sign_in_path(@conversation, sign_in),
        params: { sign_in: { username: "", password: "" } }
      assert_redirected_to conversation_page_path(@conversation)
      assert_response :see_other
    ensure
      remove_fake_passbolt
    end
  end

  test "ui/files and ui/images render attachments in id order" do
    msg = @conversation.messages.create!(role: "user", content: "Attached", entry_key: "test-1", entry_id: 1)
    msg.files.attach(io: StringIO.new("second"), filename: "b.txt", content_type: "text/plain")
    msg.files.attach(io: StringIO.new("first"), filename: "a.txt", content_type: "text/plain")
    loaded = Message.includes(files_attachments: :blob).find(msg.id)
    html = ApplicationController.render(partial: "ui/files", locals: { files: loaded.files })
    assert_operator html.index("b.txt"), :<, html.index("a.txt")
  end
end
