require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# An agent's own SSH computer whose browser is behind an SSH relay that speaks
# kali-browser/1, at the relay's own address (docs/computers.md, "A browser
# behind a relay"). Set on the computer, never install-wide; a computer
# without it, install-managed SSH included, is as it was.
class SshBrowserRelayTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper
  include PassboltTestHelper

  SITE = "https://example.test/login"
  RELAY = { ssh_browser_relay_user: "relay", ssh_browser_relay_host: "kali.example.test", ssh_browser_relay_port: 2201 }.freeze

  setup do
    install_sidecar_settings
    install_fake_passbolt
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
    native_vault
  end
  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "an ssh computer given the relay by a runner step goes through it, with the relay's own address granted per call" do
    settings do
      @agent.create_computer!(provider: "ssh", state: "on", **machine)
      # As the install's runner step sets it (docs/computers.md).
      Agent.find(@agent.id).computer.update!(ssh_browser_relay_user: "relay", ssh_browser_relay_host: "kali.example.test", ssh_browser_relay_port: 2201)
      assert_includes @agent.reload.available_own_tools.map(&:tool_name), "sign_in_with_saved_password"
      assert_equal({ contract: "kali-browser/1", host: "kali.example.test", port: 2201, user: "relay" }, @agent.computer.browser_relay)
      assert_not @agent.computer.retains_browser?
      computer = @agent.conversation.definition[:computer]
      assert_equal({ provider: "ssh", host: "agent-box.example.test", user: "agent", folder: "/home/agent/work", keyring: "agent-#{@agent.id}",
                     notesFile: true, browserRelay: true }, computer, "the address is granted per call, never in the definition")

      post "/agent/accesses", params: relay_grant, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal({ "contract" => "kali-browser/1", "host" => "kali.example.test", "port" => 2201, "user" => "relay",
                     "conversationId" => @conversation.durable_id }, response.parsed_body["browserRelay"])
      assert_empty passbolt_calls
      assert_empty @vault_requests, "the relay's key is in the computer's keyring, never read from the vault"
    end
  end

  test "a computer without the relay is unchanged: an ssh one and an install-managed one keep their Sprite and get no relay" do
    settings do
      @agent.create_computer!(provider: "ssh", state: "on", **machine)
      assert_nil @agent.computer.browser_relay
      assert @agent.computer.retains_browser?
      assert_equal true, @agent.reload.conversation.definition.dig(:computer, :retainedBrowser)
      post "/agent/accesses", params: relay_grant, headers: rails_bearer, as: :json
      assert_nil response.parsed_body["browserRelay"]
    end
    configured = { workspace_id: @agent.workspace_id.to_s, agent_ids: @agent.id.to_s, host: "shared-box.example.test", user: "runner",
                   base: "/srv/work", keyring: "configured-review" }
    settings(%w[ sprites configured_ssh ]) do
      with_setting(:pi_durable, :configured_ssh, configured) do
        # Left over from when it was standard SSH: install-managed SSH ignores it.
        @agent.computer.update_columns(provider: "configured_ssh", **RELAY)
        computer = @agent.computer.reload
        assert_nil computer.browser_relay
        assert computer.retains_browser?
        definition = @agent.reload.conversation.definition[:computer]
        assert_equal true, definition[:retainedBrowser]
        assert_not definition.key?(:browserRelay)
        post "/agent/accesses", params: relay_grant.merge(configuredSsh: true), headers: rails_bearer, as: :json
        assert_equal "configured-review", response.parsed_body.dig("configuredSsh", "keyring")
        assert_nil response.parsed_body["browserRelay"]
      end
    end
    assert_empty @vault_requests
  end

  test "no relay for a held computer, one that is off, another kind or an unasked grant" do
    settings do
      @agent.create_computer!(provider: "ssh", state: "on", **machine, **RELAY)
      post "/agent/accesses", params: relay_grant.except(:browserRelay), headers: rails_bearer, as: :json
      assert_nil response.parsed_body["browserRelay"]

      @agent.computer.hold!
      assert_nil @agent.computer.browser_relay
      post "/agent/accesses", params: relay_grant, headers: rails_bearer, as: :json
      assert_nil response.parsed_body["browserRelay"]
      @agent.computer.release!

      @agent.computer.update!(state: "off")
      assert_nil @agent.computer.browser_relay
      @agent.computer.update!(state: "on", provider: "sprites")
      assert_nil @agent.computer.browser_relay
      post "/agent/accesses", params: relay_grant, headers: rails_bearer, as: :json
      assert_nil response.parsed_body["browserRelay"]
    end
  end

  test "an approved fill on the relay collects the password once, from the item approved" do
    settings do
      @agent.create_computer!(provider: "ssh", state: "on", **machine, **RELAY)
      invoke("sign_in_with_saved_password", { "name" => "Example" })
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Example" })
      perform_enqueued_jobs(only: InvocationCallJob)
      done = invoke("sign_in_with_saved_password", { "name" => "Example" })
      assert_equal true, done["fill"]
      assert_equal [ SITE ], done["result"]["sites"]

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal PASSWORD, response.parsed_body["password"]
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone
    end
  end

  private
    def settings(computers = %w[ sprites ssh ], &block) = with_setting(:pi_durable, :computers, computers, &block)

    def machine = { ssh_host: "agent-box.example.test", ssh_user: "agent", folder: "/home/agent/work" }

    def relay_grant
      { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s, conversationId: @conversation.durable_id, browserRelay: true }
    end

    def invoke(tool, arguments, call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool:, arguments:, call_id:), headers: rails_bearer, as: :json
      response.parsed_body
    end

    def redeem
      payload = invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments: { "name" => "Example" })
      payload.slice(:actorId, :workspaceId, :conversationId, :taskId, :callId).merge(screenCheck: "exact-origin-v1")
    end

    # The install's vault over https, in process, with one saved sign-in; it counts every touch.
    def native_vault
      Rails.application.config.x.passbolt[:url] = "https://passwords.example"
      @vault_requests = []
      vault_user = "11111111-1111-4111-8111-111111111111"
      example = { "id" => "22222222-2222-4222-8222-222222222222", "name" => "Example", "uri" => SITE, "uris" => [ SITE ] }
      install_fake_native_vault do |operation, id, answers, include_vault_user: false, **|
        @vault_requests << [ operation, id ]
        owned = include_vault_user ? example.merge("vault_user_id" => vault_user) : example
        case operation
        when "list" then [ owned ]
        when "metadata" then owned
        when "read", "screen-read" then answers.fetch("read").merge(example)
        end
      end
    end
end
