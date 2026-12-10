require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Setup over the thread: an agent sends its owner a link to its computer's
# screen in a text or an email (screen_link). The link is signed for that one
# person and lasts ten minutes; it opens the screen page they could reach
# signed in, and nothing for anyone else or later.
class ScreenLinksTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username("owner")
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @agent = @owner.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
  end

  teardown { remove_sidecar_settings }

  test "the owner taps the link from the thread, signs in, and lands on the screen" do
    result = use("screen_link")
    assert_match %r{\Alocalhost/s/[0-9A-Za-z-]+\z}, result.fetch(:link), "bare, as a text autolinks it, at the short /s/ path"
    link = path_of(result.fetch(:link))
    assert_in_delta 10.minutes.from_now, Time.iso8601(result.fetch(:expiresAt)), 5

    reset!
    get link
    assert_redirected_to sign_in_path, "a link alone signs no one in"
    sign_in_via_ajent
    assert_equal conversation_screen_path(@conversation), path
    assert_select "[data-controller=screen] [data-screen-target=display]"
  end

  test "on a short host the link is a bare x.test/s/ link of at most 70 characters, and it opens the screen" do
    link = with_setting(:app, :url, "https://x.test") { use("screen_link").fetch(:link) }
    assert_match %r{\Ax\.test/s/[0-9A-Za-z-]+\z}, link
    assert_operator link.length, :<=, 70, link
    get path_of(link)
    assert_redirected_to conversation_screen_path(@conversation)
  end

  test "another person's sign-in is refused" do
    link = link_path
    mallory = create_user(name: "Mallory")
    reset!
    sign_in_via_ajent(subject: mallory.oidc_sub, email: mallory.email, name: "Mallory")
    get link
    assert_response :not_found
  end

  test "after ten minutes the link is refused, even to the owner" do
    link = link_path
    travel 10.minutes + 1.second
    get link
    assert_response :not_found
  end

  test "a tampered link is refused" do
    link = link_path
    get link.sub(/.\z/) { it == "a" ? "b" : "a" }
    assert_response :not_found
  end

  test "only an agent with a screen has the tool, and with none it refuses" do
    assert_includes @agent.reload.available_own_tools.map(&:tool_name), "screen_link"
    @agent.computer.update!(state: "off")
    assert_not_includes @agent.reload.available_own_tools.map(&:tool_name), "screen_link"
    assert_nil use("screen_link")[:link], "a call once the screen is gone gets no link"
  end

  private
    # The link's address on this site: its host is the install's (APP__URL), not the test's.
    def link_path = path_of(use("screen_link").fetch(:link))

    # A bare link, as a phone opens it.
    def path_of(link) = URI("https://#{link}").path

    def use(tool, arguments = {}, call_id: "toolu_1")
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool,
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys.fetch(:result)
    end
end
