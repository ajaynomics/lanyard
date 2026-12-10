require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Agents::ComputersControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end

  test "the person turns their agent's computer on and off from its settings" do
    get agent_computer_path(@agent)
    assert_select "#computer", /has no files or shell/
    assert_select "#computer input[type=checkbox][role=switch][name='computer[state]']:not([checked])"

    patch agent_computer_path(@agent), params: { computer: { provider: "local", state: "on" } }
    assert_redirected_to agent_computer_path(@agent)
    assert @agent.reload.computer.on?
    follow_redirect!
    assert_select "#computer", /can read and write files and run commands/
    assert_select "#computer input[name='computer[state]'][checked]"
    assert_select "#settings_saved", "Saved"

    patch agent_computer_path(@agent), params: { computer: { provider: "local", state: "off" } }
    assert_not @agent.reload.computer.on?
    assert_nil @agent.conversation.definition[:computer]
  end

  # A self-serve owner has no Computer settings, so no change to her assistant's computer from here.
  test "self-serve has no computer settings: not found, and never a shell on the install's machine" do
    @agent.workspace.update!(self_serve: true)
    get agent_computer_path(@agent)
    assert_response :not_found
    patch agent_computer_path(@agent), params: { computer: { provider: "local", state: "on" } }
    assert_response :not_found
    assert_nil @agent.reload.computer

    @agent.create_computer!(provider: "sprites", state: "on")
    patch agent_computer_path(@agent), params: { computer: { state: "off" } }
    assert_response :not_found
    assert @agent.reload.computer.on?
  end

  test "self-serve is refused a shell on a machine (ssh), even with the machine filled in" do
    @agent.workspace.update!(self_serve: true)
    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "on",
      ssh_host: "machine.example.test", ssh_user: "jordan", folder: "/home/jordan/work", ssh_port: "2222" } }

    assert_response :not_found
    assert_nil @agent.reload.computer
    assert_nil @agent.conversation.definition[:computer]

    @agent.create_computer!(provider: "sprites", state: "on")
    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "on",
      ssh_host: "machine.example.test", ssh_user: "jordan", folder: "/home/jordan/work" } }
    assert_response :not_found
    assert_equal "sprites", @agent.reload.computer.provider, "her Sprite is not swapped for a shell"
  end

  test "the notes file is read unless the person turns it off" do
    get agent_computer_path(@agent)
    assert_select "#computer label", text: /Notes file\s*AGENTS\.md on its computer, read at the start of each reply, up to 32 KB\./
    assert_select "#computer input[type=checkbox][name='computer[notes_file]'][checked]"

    patch agent_computer_path(@agent), params: { computer: { provider: "local", state: "on", notes_file: "0" } }
    assert_not @agent.reload.computer.notes_file
    assert_equal({ provider: "local", notesFile: false }, @agent.conversation.definition[:computer])
  end

  test "a kind this environment does not offer is refused" do
    patch agent_computer_path(@agent), params: { computer: { provider: "docker", state: "on" } }

    assert_redirected_to agent_computer_path(@agent)
    assert_nil @agent.reload.computer
    assert_match(/Provider/, flash[:alert])
  end

  test "standard SSH saves a port, defaults to 22, and refuses invalid ports" do
    patch agent_computer_path(@agent), params: { computer: { provider: "ssh", state: "on",
      ssh_host: "machine.example.test", ssh_user: "jordan", folder: "/home/jordan/work", ssh_port: "2222" } }
    assert_redirected_to agent_computer_path(@agent)
    assert_equal 2222, @agent.reload.conversation.definition.dig(:computer, :port)
    assert_equal 2222, @agent.computer.ssh_port
    follow_redirect!
    assert_select "#computer input[name='computer[ssh_port]'][value='2222'][min='1'][max='65535']"

    [ "0", "65536", "22.5", "2e2", "2222else", "not-a-port" ].each do |invalid|
      patch agent_computer_path(@agent), params: { computer: { ssh_port: invalid } }
      assert_match(/Ssh port/i, flash[:alert])
      assert_equal 2222, @agent.computer.reload.ssh_port
    end

    patch agent_computer_path(@agent), params: { computer: { notes_file: "0" } }
    assert_equal 2222, @agent.computer.reload.ssh_port, "an omitted field does not clear a saved port"

    [ [ 22 ], { value: 22 }, false ].each do |invalid|
      patch agent_computer_path(@agent), params: { computer: { ssh_port: invalid, notes_file: true } }, as: :json
      assert_match(/Ssh port/i, flash[:alert])
      assert_equal 2222, @agent.computer.reload.ssh_port
      assert_not @agent.computer.notes_file?
    end

    [ 1, 65_535 ].each do |port|
      patch agent_computer_path(@agent), params: { computer: { ssh_port: port.to_s } }
      assert_equal port, @agent.reload.conversation.definition.dig(:computer, :port)
      assert_equal port, @agent.computer.ssh_port
    end

    patch agent_computer_path(@agent), params: { computer: { ssh_port: "22" } }
    assert_equal 22, @agent.computer.reload.ssh_port
    assert_not @agent.reload.conversation.definition.fetch(:computer).key?(:port), "explicit 22 keeps the legacy endpoint"

    patch agent_computer_path(@agent), params: { computer: { ssh_port: "" } }
    assert_nil @agent.computer.reload.ssh_port
    assert_equal 22, @agent.reload.conversation.definition.fetch(:computer).fetch(:port, 22)
  end

  test "someone else's agent is not found" do
    other = create_user(name: "Other").agents.sole

    patch agent_computer_path(other), params: { computer: { provider: "local", state: "on" } }

    assert_response :not_found
    assert_nil other.reload.computer
  end
end
