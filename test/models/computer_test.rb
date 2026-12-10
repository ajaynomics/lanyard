require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ComputerTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { @agent = create_user.agents.sole }

  test "an agent without a computer, or with one that is off, sends none; turning one on changes the definition" do
    assert_nil @agent.conversation.definition[:computer]
    off = @agent.conversation.definition[:digest]

    @agent.create_computer!(provider: "local", state: "off")
    assert_nil @agent.reload.conversation.definition[:computer]
    assert_equal off, @agent.conversation.definition[:digest]

    @agent.computer.update!(state: "on")
    assert_equal({ provider: "local", notesFile: true }, @agent.reload.conversation.definition[:computer])
    assert_not_equal off, @agent.conversation.definition[:digest]
  end

  test "only the configured agent with an available default declares the named pilot computer" do
    @agent.create_computer!(provider: "local", state: "on")
    other = create_user(name: "Bea").agents.sole
    other.create_computer!(provider: "local", state: "on")
    baseline = @agent.conversation.definition
    assert_not baseline.key?(:namedComputers)
    with_setting(:pi_durable, :named_computer_agent_id, @agent.id.to_s) do
      with_setting(:pi_durable, :named_computer, "review-box") do
        definition = @agent.conversation.definition
        assert_equal({ "review-box" => { provider: "boxd", name: "review-box" } }, definition[:namedComputers])
        assert_equal baseline[:computer], definition[:computer]
        assert_not_equal baseline[:digest], definition[:digest]
        assert_not other.conversation.definition.key?(:namedComputers)
        @agent.computer.hold!
        assert_not @agent.conversation.definition.key?(:namedComputers)
      end
    end
  end

  test "a self-serve workspace's agent has its Sprite, which sleeps when idle, but never a shell on a machine or the named pilot" do
    @agent.create_computer!(provider: "sprites", state: "on")
    with_setting(:pi_durable, :named_computer_agent_id, @agent.id.to_s) do
      with_setting(:pi_durable, :named_computer, "review-box") do
        assert_includes @agent.sidecar_tool_names, "bash"
        assert_not @agent.conversation.definition[:computer].key?(:idleStop), "an ordinary Sprite never sleeps for idleness"
        assert @agent.conversation.definition[:namedComputers].present?

        @agent.workspace.update!(self_serve: true)
        @agent.reload
        assert_empty %w[ read write edit bash desktop visit_website ] - @agent.sidecar_tool_names
        assert_equal true, @agent.conversation.definition[:computer][:idleStop]
        assert_not @agent.conversation.definition.key?(:namedComputers)
        assert @agent.conversation.shareable_screen?

        @agent.computer.update_columns(provider: "local")
        @agent.reload
        assert_not @agent.computer.on?, "a shell on the install's own machine stays off"
        assert_nil @agent.conversation.definition[:computer]
        assert_equal [ "sprites" ], Computer.providers(@agent) & %w[ sprites local ssh ]
      end
    end
  end

  test "the notes file switch is part of the computer the sidecar receives, so turning it off changes the digest" do
    @agent.create_computer!(provider: "local", state: "on")
    on = @agent.conversation.definition[:digest]

    @agent.computer.update!(notes_file: false)

    assert_equal({ provider: "local", notesFile: false }, @agent.reload.conversation.definition[:computer])
    assert_not_equal on, @agent.conversation.definition[:digest]
  end

  test "a sprite name prefix is named after the agent, and the sidecar gets it" do
    computer = @agent.create_computer!(provider: "sprites", state: "on")

    assert_equal "durable-assistants-test-b#{@agent.id}", computer.name
    assert_equal({ provider: "sprites", name: computer.name, notesFile: true }, @agent.reload.conversation.definition[:computer])
  end

  test "a deployment names its Sprites with its own prefix, and a stored name is never rebuilt" do
    with_setting(:pi_durable, :sprite_prefix, "acme") do
      computer = @agent.create_computer!(provider: "sprites", state: "on")
      assert_equal "acme-test-b#{@agent.id}", computer.name

      computer.update!(state: "off")
      assert_equal "acme-test-b#{@agent.id}", computer.reload.name
    end
  end

  # Its install's Sprites token reaches only its own prefix, so a Sprite under
  # an older one can't be made or woken (403 scope_violation).
  test "a computer named before its install's Sprites took another prefix starts under the new one, keeping its number, with nothing written" do
    computer = with_setting(:pi_durable, :sprite_prefix, "before") { @agent.create_computer!(provider: "sprites", state: "on") }
    imported = create_user(name: "Bea").agents.sole
    theirs = with_setting(:pi_durable, :sprite_prefix, "before") { imported.create_computer!(provider: "sprites", state: "on", name: "before-test-b999") }

    assert_equal "durable-assistants-test-b#{@agent.id}", computer.reload.name
    assert_equal({ provider: "sprites", name: "durable-assistants-test-b#{@agent.id}", notesFile: true }, @agent.reload.conversation.definition[:computer])
    assert_equal "durable-assistants-test-b999", theirs.reload.name, "an imported Sprite's number is never rebuilt"
    assert_equal [ "before-test-b#{@agent.id}", "before-test-b999" ], Computer.where(id: [ computer, theirs ]).order(:id).pluck(:name)
  end

  test "a name of another shape is left as it is, and a prefix with a dash is kept whole" do
    computer = @agent.create_computer!(provider: "sprites", state: "on", name: "kept-box")
    assert_equal "kept-box", computer.reload.name

    with_setting(:pi_durable, :sprite_prefix, "two-part") do
      computer.update!(name: "two-part-test-b#{@agent.id}")
      assert_equal "two-part-test-b#{@agent.id}", computer.reload.name
    end
    assert_equal "durable-assistants-test-b#{@agent.id}", computer.reload.name
  end

  # An operator rebuilding the Sprite holds the computer, so nothing the agent
  # does makes a fresh one meanwhile; the sidecar learns it from the computer it receives.
  test "an operator's hold reaches the sidecar in the computer it receives, and releasing it puts it back" do
    computer = @agent.create_computer!(provider: "sprites", state: "on")
    before = @agent.conversation.definition[:digest]

    computer.hold!
    assert computer.reload.held?
    assert_equal({ provider: "sprites", name: computer.name, notesFile: true, held: true }, @agent.reload.conversation.definition[:computer])
    assert_not_equal before, @agent.conversation.definition[:digest]

    computer.release!
    assert_not computer.reload.held?
    assert_nil computer.held_at
    assert_equal({ provider: "sprites", name: computer.name, notesFile: true }, @agent.reload.conversation.definition[:computer])
    assert_equal before, @agent.conversation.definition[:digest]
  end

  test "only the kinds this environment offers, and names a Sprite accepts" do
    assert_not @agent.build_computer(provider: "docker").valid?
    assert_not @agent.build_computer(provider: "local", state: "maybe").valid?
    assert_not @agent.build_computer(provider: "sprites", name: "Not A Name").valid?
  end

  test "over SSH the sidecar gets the machine, the user and the folder, all three needed before it goes on" do
    computer = @agent.create_computer!(provider: "ssh", state: "off", ssh_host: "homeserver")
    assert_nil computer.ssh_address, "filled in one at a time while off"
    assert_not computer.update(state: "on")
    assert_equal [ "Ssh user can’t be blank", "Folder can’t be blank" ], computer.errors.full_messages

    computer.update!(ssh_user: " jordan ", folder: "/home/jordan/work", state: "on")
    assert_equal "jordan@homeserver:/home/jordan/work", computer.ssh_address
    assert_equal({ provider: "ssh", host: "homeserver", user: "jordan", folder: "/home/jordan/work", keyring: "agent-#{@agent.id}", notesFile: true },
      @agent.reload.conversation.definition[:computer])
  end

  test "each agent's SSH computer uses its own keyring, even two of one person's on one machine; a pinned one keeps its own" do
    @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "alice", folder: "/home/alice")
    another = @agent.user.personal_workspace.agents.create!(Agent.starter(:assistant).merge(user: @agent.user, name: "Robin", email_name: "robin"))
    theirs = another.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "alice", folder: "/home/alice/robin")
    assert_equal [ "agent-#{@agent.id}", "agent-#{another.id}" ], [ @agent.computer.ssh_keyring, theirs.ssh_keyring ]
    assert_equal "agent-#{another.id}", another.reload.conversation.definition.dig(:computer, :keyring)

    theirs.update!(ssh_keyring: "person-#{another.user_id}")
    assert_equal "person-#{another.user_id}", another.reload.conversation.definition.dig(:computer, :keyring), "an existing computer keeps its person's key"
  end

  test "a machine's user that is another person's is refused" do
    @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "alice", folder: "/home/alice")
    bob = create_user(name: "Bob").agents.sole
    computer = bob.build_computer(provider: "ssh", state: "off", ssh_host: "homeserver", ssh_user: "alice")
    assert_not computer.valid?
    assert_equal [ "Ssh user is another person’s on homeserver: ask them, or use a user of your own" ], computer.errors.full_messages
    assert bob.build_computer(provider: "ssh", state: "off", ssh_host: "homeserver", ssh_user: "bob").valid?
  end

  test "an SSH computer refuses what the sidecar would: an option for a host, a user that is not one, a folder that climbs out" do
    computer = @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
    { ssh_host: "-oProxyCommand=sh", ssh_user: "Jordan Reyes" }.each do |field, value|
      assert_not computer.update(field => value), field
      computer.reload
    end
    [ "work", "/home/jordan/../root", "/home/jordan\nwork" ].each { assert_not computer.reload.update(folder: it), it }
  end

  test "a browser relay needs its user, host and port together, each one the sidecar accepts, on this agent's own key and without the guest screen" do
    computer = @agent.create_computer!(provider: "ssh", state: "on", ssh_host: "agent-box.example.test", ssh_user: "agent", folder: "/home/agent/work")
    relay = { ssh_browser_relay_user: "relay", ssh_browser_relay_host: "kali.example.test", ssh_browser_relay_port: 2201 }
    assert computer.update(relay)
    assert_equal({ contract: "kali-browser/1", host: "kali.example.test", port: 2201, user: "relay" }, computer.browser_relay)

    { ssh_browser_relay_user: [ "root;sh", "-oProxyCommand", "Relay" ], ssh_browser_relay_host: [ "-oProxyCommand=sh", "kali example", "kali_box" ],
      ssh_browser_relay_port: [ 0, 65_536, "22.5" ] }.each do |field, invalids|
      invalids.each do |invalid|
        assert_not computer.reload.update(field => invalid), "#{field} #{invalid.inspect}"
        assert computer.errors.key?(field), "#{field} #{invalid.inspect}"
      end
    end
    relay.each_key do |field|
      assert_not computer.reload.update(field => nil), "a relay without its #{field}"
      assert computer.errors.key?(field), field
    end

    assert computer.reload.update(ssh_browser_relay_user: " relay2 ", ssh_browser_relay_host: " KALI.example.test ")
    assert_equal [ "relay2", "KALI.example.test" ], [ computer.ssh_browser_relay_user, computer.ssh_browser_relay_host ]

    assert_not computer.reload.update(ssh_keyring: "person-#{@agent.user_id}")
    assert computer.errors.key?(:ssh_browser_relay_host)
    assert_not computer.reload.update(ssh_guest_screen: true, ssh_screen_display: ":0", ssh_screen_port: 6080)
    assert computer.errors.key?(:ssh_browser_relay_host)

    assert computer.reload.update(ssh_browser_relay_user: "", ssh_browser_relay_host: "", ssh_browser_relay_port: "")
    assert_nil computer.browser_relay
    assert_equal [ nil, nil, nil ], [ computer.ssh_browser_relay_user, computer.ssh_browser_relay_host, computer.ssh_browser_relay_port ]
  end
end
