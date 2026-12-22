require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/fake_oauth_mcp"

# A connect link the agent texted or mailed its owner (Tool::LinkToConnect)
# opens on a phone, so the service's sign-in ends on one plain page, not in
# the app, and the agent is told, so it confirms on the channel the link went
# out on. A Connect pressed in the app still comes back to its thread.
class ConnectLinkEndsHeadlessTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  OAUTH_URL = "https://oauth.example.test/mcp".freeze
  GALLERY = { fake: { label: "Fake Mail", url: OAUTH_URL, description: "Made up for a test." } }.freeze

  setup do
    @fake = FakeOauthMcp.new
    stub_request(:any, %r{\Ahttps://oauth\.example\.test/}).to_rack(@fake)
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.create_computer!(provider: "sprites", state: "on")
    create_conversation(@agent)
    @turns = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions\z}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
  end

  test "a connect started from the agent's link ends on the plain page, and the agent is told once" do
    with_setting(:connectors, :gallery, GALLERY) do
      callback = press_connect_on_the_link
      get callback

      assert_response :ok
      assert_equal "Connected. You can close this page.", css_select("main").text.squish
      assert_select "main.outside"
      assert_select "nav", false, "no app chrome"
      perform_enqueued_jobs(only: McpServerRefreshJob)
      told = told_in_thread
      assert_equal 1, told.size, "told once"
      assert_match "Fake Mail is connected.", told.sole.payload
      assert_match "where you sent the link", told.sole.payload
      assert_requested @turns, times: 1
    end
  end

  test "a tell the sidecar turned away is tried again with the same request id, and the service is not listed again" do
    with_setting(:connectors, :gallery, GALLERY) do
      get press_connect_on_the_link
      @turns = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions\z})
        .to_return({ status: 500, body: "{}" }, { status: 202, body: { id: 1, status: "queued" }.to_json })
      perform_enqueued_jobs(only: McpServerRefreshJob)
      perform_enqueued_jobs(only: McpServerRefreshJob) # the retry

      assert_requested(:post, OAUTH_URL, times: 1) { it.body.include?("tools/list") }
      ids = told_in_thread.map(&:request_id)
      assert_equal 1, ids.uniq.size, "one tell, under one id"
      assert_requested @turns, times: 2
    end
  end

  test "a connect from a link whose thread is gone ends on its connector page, as one from the app" do
    with_setting(:connectors, :gallery, GALLERY) do
      callback = press_connect_on_the_link
      @agent.conversation.destroy!
      get callback

      assert_response :redirect
      assert_no_match %r{/connect/}, response.location
      perform_enqueued_jobs(only: McpServerRefreshJob)
      assert_requested @turns, times: 0
    end
  end

  test "a connect from the agent's link that fails ends on the plain refusal, and nothing is posted" do
    with_setting(:connectors, :gallery, GALLERY) do
      callback = press_connect_on_the_link
      get callback.sub(/code=[^&]+/, "code=wrong")

      assert_response :bad_request
      assert_match "start again", css_select("main").text
      assert_select "main.outside"
      perform_enqueued_jobs(only: McpServerRefreshJob)
      assert_empty told_in_thread
    end
  end

  test "a Connect pressed in the app still comes back to its thread, and posts nothing" do
    with_setting(:connectors, :gallery, GALLERY) do
      post connectors_path(workspace_id: @agent.workspace_id),
        params: { connector: { name: "fake", gallery: "fake" }, return_to_conversation_id: @agent.conversation.id }
      get callback_from(response.location)

      assert_redirected_to conversation_page_path(@agent.conversation)
      perform_enqueued_jobs(only: McpServerRefreshJob)
      assert_empty told_in_thread
    end
  end

  test "a link opens no more once its service is connected, even one made before" do
    with_setting(:connectors, :gallery, GALLERY) do
      link = connect_link_path("fake", Tool::LinkToConnect.token(@agent, "fake"))
      get press_connect_on_the_link
      assert_response :ok

      get link
      assert_response :not_found
      assert_select "form[action*='/connectors']", false
    end
  end

  test "a link made before links were renamed opens no more: neither a three-day one nor an old signed id" do
    with_setting(:connectors, :gallery, GALLERY) do
      get connect_link_path("fake", SignedToken.generate("connect_fake", @agent.id, expires_in: 3.days))
      assert_response :not_found
      get connect_link_path("fake", @agent.signed_id(purpose: "connect_fake"))
      assert_response :not_found
    end
  end

  test "a link lasts half an hour" do
    with_setting(:connectors, :gallery, GALLERY) do
      link = connect_link_path("fake", Tool::LinkToConnect.token(@agent, "fake"))
      travel(29.minutes) { get link }
      assert_response :ok
      travel(31.minutes) { get link }
      assert_response :not_found
    end
  end

  private
    # Opens the link as the owner, signed in, and presses its one button as the page has it.
    def press_connect_on_the_link
      get connect_link_path("fake", Tool::LinkToConnect.token(@agent, "fake"))
      assert_response :ok
      form = Nokogiri::HTML(response.body).css("form").find { |f| f["action"].to_s.include?("/connectors") }
      assert form, "the link's page has its Connect button"
      fields = form.css("input[type=hidden]").to_h { |input| [ input["name"], input["value"] ] }.except("authenticity_token")
      post form["action"], params: fields
      assert_response :redirect
      callback_from(response.location)
    end

    def told_in_thread = @agent.conversation.submissions.where("request_id LIKE ?", "connected:%").to_a

    def callback_from(location) = URI(Rack::MockRequest.new(@fake).get(location).location).request_uri
end
