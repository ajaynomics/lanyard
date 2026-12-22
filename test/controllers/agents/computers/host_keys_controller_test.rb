require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

# An SSH computer's page: the folder shown plainly, the agent's key to add
# on the machine, and the machine's host key, trusted once as the person saw it.
class Agents::Computers::HostKeysControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFakeFake durable-assistants".freeze
  FINGERPRINT = "SHA256:nThbg6kXUpJWGl7E1IGOCspRomTxdCARLviKw6E5SY8".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @keyring = "agent-#{@agent.id}"
    stub_request(:get, "#{SIDECAR}/v1/computers/ssh/key?keyring=#{@keyring}").to_return(body: { publicKey: KEY }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "the person picks a machine over SSH, fills it in, and the page says plainly where the agent works and that it is not isolated" do
    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "off" } }
    follow_redirect!
    assert_select "#computer input[name='computer[ssh_host]']"
    assert_select "#ssh", /works directly in a folder on a real machine/
    assert_select "turbo-frame#ssh_host_key", { count: 0 }, "nothing to reach yet"

    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "on" } }
    assert_match(/can’t be blank/, flash[:alert])

    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work" } }
    follow_redirect!
    assert_select "#computer", /reads, writes and runs commands as jordan on homeserver, in \/home\/jordan\/work\./
    assert_select "#ssh code", "jordan@homeserver:/home/jordan/work"
    assert_select "#ssh", /Not isolated.*can do anything that user can on that machine.*kept out of the docker group/m
    assert_select "turbo-frame#ssh_host_key[src=?][loading=lazy]", agent_computer_host_key_path(@agent)

    get agent_path(@agent)
    assert_select "#delete_agent", /Its folder on homeserver is left as it is\./
  end

  test "a machine whose key is not yet trusted shows its fingerprint to compare, and the person trusts that key alone" do
    ssh_computer
    stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=#{@keyring}&user=jordan").to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)

    get agent_computer_host_key_path(@agent)
    assert_select "turbo-frame#ssh_host_key code", KEY
    assert_select "turbo-frame#ssh_host_key", /Add this agent’s key to ~jordan\/.ssh\/authorized_keys on homeserver/
    assert_select "turbo-frame#ssh_host_key code", FINGERPRINT
    assert_select "form[action=?] input[name='fingerprints[]'][value=?]", agent_computer_host_key_path(@agent), FINGERPRINT

    trusted = stub_request(:post, "#{SIDECAR}/v1/computers/ssh/host")
      .with(body: { host: "homeserver", user: "jordan", keyring: @keyring, fingerprints: [ FINGERPRINT ] }.to_json)
      .to_return(body: { trusted: true, fingerprints: [ FINGERPRINT ] }.to_json)
    post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT ], key_confirmation: key_confirmation }
    assert_requested trusted
    assert_redirected_to agent_computer_path(@agent)
    assert_equal "Trusted homeserver.", flash[:notice]
  end

  test "self-serve cannot contact an SSH machine even with a saved computer" do
    ssh_computer
    @agent.workspace.update!(self_serve: true)
    host = stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=#{@keyring}&user=jordan")
      .to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)

    get agent_computer_host_key_path(@agent)
    assert_response :not_found
    assert_not_requested host
  end

  test "a computer made before keys were per agent keeps its person's key and trust" do
    ssh_computer.update!(ssh_keyring: "person-#{@agent.user_id}")
    key = stub_request(:get, "#{SIDECAR}/v1/computers/ssh/key?keyring=person-#{@agent.user_id}").to_return(body: { publicKey: KEY }.to_json)
    host = stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=person-#{@agent.user_id}&user=jordan")
      .to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)
    get agent_computer_host_key_path(@agent)
    assert_requested key
    assert_requested host

    trusted = stub_request(:post, "#{SIDECAR}/v1/computers/ssh/host")
      .with(body: { host: "homeserver", user: "jordan", keyring: "person-#{@agent.user_id}", fingerprints: [ FINGERPRINT ] }.to_json)
      .to_return(body: { trusted: true, fingerprints: [ FINGERPRINT ] }.to_json)
    post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT ], key_confirmation: key_confirmation }
    assert_requested trusted
  end

  test "a fresh host-key preview is required after changing ports even if the key is the same" do
    computer = ssh_computer
    stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=#{@keyring}&user=jordan")
      .to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)
    endpoint = "#{SIDECAR}/v1/computers/ssh/endpoint"
    preview = stub_request(:get, "#{endpoint}?host=homeserver&keyring=#{@keyring}&port=2222&user=jordan")
      .to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)
    trust = stub_request(:post, endpoint)
      .with(body: { host: "homeserver", user: "jordan", keyring: @keyring, port: 2222, fingerprints: [ FINGERPRINT ] }.to_json)
      .to_return(body: { trusted: true, fingerprints: [ FINGERPRINT ] }.to_json)

    get agent_computer_host_key_path(@agent)
    old_confirmation = key_confirmation
    computer.update!(ssh_port: 2222)
    post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT ], key_confirmation: old_confirmation }
    assert_match(/current machine and SSH port\. Nothing was trusted/, flash[:alert])
    assert_not_requested trust

    get agent_computer_host_key_path(@agent)
    assert_requested preview
    assert_select "turbo-frame#ssh_host_key", /homeserver:2222 presents this key/
    confirmation = key_confirmation
    post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT + "different" ], key_confirmation: confirmation }
    assert_match(/Nothing was trusted/, flash[:alert])
    assert_not_requested trust

    post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT ], key_confirmation: confirmation }
    assert_requested trust
    assert_equal "Trusted homeserver:2222.", flash[:notice]
  end

  test "a key that changed since the person looked is not trusted, and a machine out of reach says so" do
    ssh_computer
    stub_request(:post, "#{SIDECAR}/v1/computers/ssh/host").to_return(status: 409, body: { error: "host_key_changed" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=#{@keyring}&user=jordan")
      .to_return(body: { trusted: false, fingerprints: [ FINGERPRINT ] }.to_json)
    get agent_computer_host_key_path(@agent)
    trust_report = assert_error_reported(RuntimeError) do
      post agent_computer_host_key_path(@agent), params: { fingerprints: [ FINGERPRINT ], key_confirmation: key_confirmation }
    end
    assert trust_report.handled
    assert_includes trust_report.error.message, "DurableAssistants::PiDurable::Client::Error"
    assert_equal({ agent_id: @agent.id, status: 409 }, trust_report.context.slice(:agent_id, :status))
    assert_match(/not the one you saw\. Nothing was trusted/, flash[:alert])

    stub_request(:get, "#{SIDECAR}/v1/computers/ssh/host?host=homeserver&keyring=#{@keyring}&user=jordan").to_return(status: 502, body: { error: "host_unreachable" }.to_json)
    fetch_report = assert_error_reported(RuntimeError) { get agent_computer_host_key_path(@agent) }
    assert fetch_report.handled
    assert_includes fetch_report.error.message, "DurableAssistants::PiDurable::Client::Error"
    assert_equal({ agent_id: @agent.id, status: 502 }, fetch_report.context.slice(:agent_id, :status))
    assert_select "turbo-frame#ssh_host_key", /homeserver could not be reached from the app’s machine/
  end

  test "there is nothing to trust for a computer that is not over SSH, nor for someone else's agent" do
    @agent.create_computer!(provider: "local", state: "on")
    get agent_computer_host_key_path(@agent)
    assert_response :not_found

    other = create_user(name: "Robin").agents.sole
    other.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "robin", folder: "/home/robin")
    post agent_computer_host_key_path(other), params: { fingerprints: [ FINGERPRINT ] }
    assert_response :not_found
  end

  private
    def key_confirmation = css_select("input[name='key_confirmation']").sole["value"]

    def ssh_computer
      @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
    end
end
