require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Every agent whose work runs over SSH keeps its Sprite for the screen: the
# shell and files on the SSH machine, the browser and desktop on the Sprite
# (docs/computers.md, "A screen beside SSH").
class Agents::RetainedBrowserTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent
    install_sidecar_settings
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: signed in above
    @agent = @person.agents.sole
    @thread = @agent.conversation
    @thread.update!(durable_id: "42")
    @ssh = { workspace_id: @agent.workspace_id.to_s, agent_ids: @agent.id.to_s,
             host: "work.example.test", user: "runner", base: "/srv/work", keyring: "configured-review" }
  end

  teardown { remove_sidecar_settings }

  test "an install-managed SSH computer keeps its Sprite for the screen, with no list of agents" do
    settings do
      computer = @agent.create_computer!(provider: "configured_ssh", state: "on")
      granted = assert_retained_screen(computer)
      assert_equal "configured-review", granted.dig("configuredSsh", "keyring")
    end
  end

  # The sidecar brings a kept Sprite's guest files only when told its image is
  # not kept; unsaid, it leaves them (agent/computers.mjs, wakeKept).
  test "an SSH computer's kept Sprite says keep_image, either way, in its grant and its screen request" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    settings do
      computer = @agent.create_computer!(provider: "configured_ssh", state: "on")
      assert_predicate computer.ssh_host, :blank?, "as an install-managed computer has, its host is the install's"
      [ false, true ].each do |kept|
        computer.update!(keep_image: kept)
        grant
        assert_equal kept, response.parsed_body.dig("retainedBrowser", "keepImage")
        assert_raises(DurableAssistants::PiDurable::Client::Error) { @thread.reload.screen(retained: true) { flunk "no screen opened" } }
      end
    end

    queries = urls.map { URI.decode_www_form(URI(it).query).to_h }
    assert_equal [ nil, nil ], queries.map { it["computer"] }, "a retained screen names no computer"
    assert_equal [ "false", "true" ], queries.map { it["keepImage"] }
  ensure
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "an agent's own SSH computer, in a workspace that is not its person's own, keeps its Sprite for the screen" do
    team = Workspace.create!(name: "Team")
    team.memberships.create!(user: @person, role: "owner")
    @agent.update!(workspace: team)
    settings do
      computer = @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
      assert_nil assert_retained_screen(computer)["configuredSsh"]
    end
  end

  test "no screen beside SSH while the computer is held, the agent paused, or the install offers no Sprites" do
    computer = nil
    settings do
      computer = @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
      computer.hold!
      assert_no_retained_screen "held"
      computer.release!
      @agent.update!(paused_at: Time.current)
      assert_no_retained_screen "paused", paused: true
      @agent.update!(paused_at: nil)
      computer.update!(state: "off")
      assert_no_retained_screen "off"
    end
    settings(computers: [ "ssh" ]) do
      computer.update!(state: "on")
      assert_no_retained_screen "no Sprites"
    end
  end

  test "standard SSH defaults to the retained screen and opting out returns to it" do
    settings do
      computer = standard_ssh
      assert_retained_screen computer
      set_guest_screen
      assert_guest_grant computer
      assert_nil @thread.definition.dig(:computer, :retainedBrowser)
      set_guest_screen(enabled: "0")
      assert_retained_screen computer.reload
    end
  end

  test "a standard SSH screen is owner only even when the install has no Sprites" do
    settings(computers: [ "ssh" ]) do
      computer = standard_ssh
      assert_no_retained_screen "off without Sprites"
      set_guest_screen
      get conversation_path(@thread)
      assert_select "a[href='#{conversation_screen_path(@thread)}']", text: "Open screen"
      assert_guest_grant computer
      get conversation_screen_path(@thread)
      assert_response :success
      assert_select "[data-controller=screen] [data-screen-target=display]"
      post conversation_screen_passes_path(@thread)
      assert_response :not_found

      computer.hold!
      get conversation_screen_path(@thread), headers: { "Upgrade" => "websocket", "Connection" => "Upgrade", "Origin" => "http://localhost" }
      assert_includes [ 404, 503 ], response.status
      grant
      assert_nil response.parsed_body["sshScreen"], "the old grant cannot open another socket while held"
    end
  end

  test "a workspace member who can read the conversation cannot open its guest screen" do
    settings(computers: [ "ssh" ]) do
      team = Workspace.create!(name: "Screen team")
      team.memberships.create!(user: @person, role: "owner")
      member = create_user(name: "Bob")
      team.memberships.create!(user: member, role: "member")
      @agent.update!(workspace: team)
      standard_ssh
      set_guest_screen
      assert @agent.computer.reload.guest_screen_selected?

      sign_in_via_ajent(subject: member.oidc_sub, email: member.email, name: member.name)
      get conversation_path(@thread)
      assert_response :success
      assert_select "a[href='#{conversation_screen_path(@thread)}']", count: 0
      get conversation_screen_path(@thread)
      assert_response :not_found
    end
  end

  test "a legacy SSH keyring cannot select a guest screen" do
    settings do
      computer = standard_ssh
      computer.update!(ssh_keyring: "person-#{@person.id}")
      set_guest_screen
      assert_match "requires standard SSH with this agent’s own key", flash[:alert]
      assert_not computer.reload.guest_screen_selected?
      assert_retained_screen computer
    end
  end

  test "the guest relay binds to the SSH endpoint separately from the screen port" do
    openings = []
    controller = Conversations::ScreensController
    controller.define_method(:open_screen) do |_conversation, ssh_screen:, &live|
      openings << [ ssh_screen, live ]
      head :ok
    end
    controller.class_eval { private :open_screen }
    settings do
      computer = standard_ssh
      set_guest_screen
      headers = { "Upgrade" => "websocket", "Connection" => "Upgrade",
        "Sec-WebSocket-Version" => "13", "Sec-WebSocket-Key" => SecureRandom.base64(16), "Origin" => "http://localhost" }
      get conversation_screen_path(@thread), headers: headers
      assert_response :success
      binding, live = openings.sole
      assert_equal Agent::Canonical.digest(@thread.reload.ssh_screen_for(@person)), binding
      assert live.call, "the relay stays open for its original target"

      computer.reload.update!(ssh_port: 2222)
      assert_not live.call, "a different SSH endpoint must not keep the old socket open"
      grant
      assert_equal 2222, response.parsed_body.dig("sshScreen", "ssh", "port")
      assert_equal 6082, response.parsed_body.dig("sshScreen", "port")

      get conversation_screen_path(@thread), headers: headers
      assert_response :success
      custom_binding, custom_live = openings.last
      assert_equal Agent::Canonical.digest([ "ssh-endpoint", @thread.reload.ssh_screen_for(@person) ]), custom_binding
      assert custom_live.call

      set_guest_screen(port: "6083")
      assert_not custom_live.call, "a different screen port must not keep the old socket open"
      grant
      assert_equal 6083, response.parsed_body.dig("sshScreen", "port"), "a new socket can ask for the replacement"
    end
  ensure
    controller.class_eval { remove_method :open_screen }
  end

  test "invalid guest display or port does not change the working screen" do
    settings do
      computer = standard_ssh
      set_guest_screen
      assert_guest_grant computer

      [ { display: ":-1" }, { port: "0" }, { port: "65536" }, { port: "6080junk" } ].each do |invalid|
        set_guest_screen(**invalid)
        assert flash[:alert].present?, "should reject #{invalid.inspect}"
        assert_guest_grant computer
      end
    end
  end

  private
    def standard_ssh
      @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
    end

    def set_guest_screen(enabled: "1", display: ":2", port: "6082")
      patch agent_computer_path(@agent), params: { computer: { ssh_guest_screen: enabled, ssh_screen_display: display, ssh_screen_port: port } }
    end

    def assert_guest_grant(computer)
      screen = { display: ":2", port: 6082 }
      grant
      assert_response :success
      expected = { "conversationId" => "42", "ssh" => computer.reload.descriptor.slice(:host, :user, :folder, :keyring).stringify_keys, **screen.stringify_keys }
      assert_equal expected, response.parsed_body["sshScreen"], "the live grant must name this thread's exact guest"
      assert_nil response.parsed_body["retainedBrowser"], "never offer the old Sprite while guest screen is on"
      assert_equal screen, @thread.reload.definition.dig(:computer, :sshScreen)
    end

    def assert_retained_screen(computer)
      get conversation_path(@thread)
      assert_select "a[href='#{conversation_screen_path(@thread)}']", text: "Open screen"
      assert @thread.reload.screen?
      assert_equal true, @thread.definition.dig(:computer, :retainedBrowser)
      grant
      granted = response.parsed_body
      assert_equal({ "prefix" => computer.name, "conversationId" => "42", "keepImage" => false }, granted["retainedBrowser"])

      get conversation_screen_path(@thread)
      assert_response :success
      assert_select "form[action='#{conversation_screen_passes_path(@thread)}']", count: 0
      post conversation_screen_passes_path(@thread)
      assert_response :not_found
      granted
    end

    def assert_no_retained_screen(kind, paused: false)
      get conversation_path(@thread)
      assert_select "a[href='#{conversation_screen_path(@thread)}']", { count: 0 }, kind
      get conversation_screen_path(@thread)
      assert_response :not_found, kind
      assert_not @thread.reload.screen?, kind
      assert_nil @thread.definition.dig(:computer, :retainedBrowser), kind
      grant
      assert_equal paused, response.parsed_body["paused"] == true, kind
      assert_nil response.parsed_body["retainedBrowser"], kind
    end

    # As the sidecar asks before it opens the retained screen (agent/runtime.mjs).
    def grant
      post "/agent/accesses", headers: rails_bearer, as: :json,
        params: { actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s, configuredSsh: true, retainedBrowser: true,
                 sshScreen: true, conversationId: @thread.durable_id }
    end

    def settings(computers: [ "sprites", "ssh", "configured_ssh" ], &block)
      with_setting(:pi_durable, :computers, computers) do
        with_setting(:pi_durable, :configured_ssh, @ssh, &block)
      end
    end
end
