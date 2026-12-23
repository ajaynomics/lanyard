require "test_helper"

# Sign-up is open to anyone the provider verified: no list to be on.
class OpenSignUpTest < ActionDispatch::IntegrationTest
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "a brand-new account at the provider gets a person and a workspace on first sign-in, and lands on the sign-up card" do
    with_setting(:app, :sign_up_card, true) do
      sign_in_via_ajent(subject: "sub-new", email: "new.person@example.net", name: "New Person", email_verified: true, ordinary: false)

      person = User.find_by!(oidc_sub: "sub-new") # tenancy-ok: test reads the person it signed in
      assert_equal "new.person@example.net", person.email
      assert_equal [ person.personal_workspace ], person.workspaces.to_a
      assert_equal person.personal_workspace, person.starter.workspace
      assert_equal edit_sign_up_path, path
    end
  end

  # The system tests sign in as someone the install knows, in an ordinary
  # workspace (ApplicationSystemTestCase#mock_ajent_auth); this keeps the
  # sign-up they skip honest: someone new is self-serve, and refused there.
  test "someone new signs up into a self-serve workspace, where an outside connector is still refused" do
    sign_in_via_ajent(subject: "sub-new", email: "new.person@example.net", name: "New Person", ordinary: false)

    person = User.find_by!(oidc_sub: "sub-new") # tenancy-ok: test reads the person it signed in
    assert person.personal_workspace.self_serve?
    connector = person.personal_workspace.mcp_servers.new(name: "outside", url: "https://mcp.example.test/mcp", user: person)
    assert_not connector.save
    assert_equal [ "This connector is not available in self-serve workspaces." ], connector.errors.full_messages
  end

  test "someone new signs up with their agent's computer on from birth, a Sprite that sleeps when idle" do
    with_setting(:app, :starter_computer, "sprites") do
      sign_in_via_ajent(subject: "sub-new", email: "new.person@example.net", name: "New Person", ordinary: false)

      agent = User.find_by!(oidc_sub: "sub-new").starter # tenancy-ok: test reads the person it signed in
      assert agent.workspace.self_serve?
      assert agent.computer.on?, "a self-serve agent gets its computer at birth, as any other"
      assert_equal({ provider: "sprites", name: agent.computer.name, idleStop: true, notesFile: true }, agent.conversation.definition[:computer])
    end
  end

  test "someone new signs up with a boxd computer when self_serve_boxd and starter_computer are boxd" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      with_setting(:pi_durable, :self_serve_boxd, true) do
        with_setting(:app, :starter_computer, "boxd") do
          sign_in_via_ajent(subject: "sub-boxd", email: "boxd.person@example.net", name: "Boxd Person", ordinary: false)

          agent = User.find_by!(oidc_sub: "sub-boxd").starter # tenancy-ok: test reads the person it signed in
          assert agent.workspace.self_serve?
          assert agent.computer.boxd?
          assert agent.computer.on?
          assert_equal({ provider: "boxd", name: agent.computer.name, idleStop: true, notesFile: true }, agent.conversation.definition[:computer])
        end
      end
    end
  end

  test "someone the install already knows keeps an ordinary workspace, where the same connector is added" do
    sign_in_via_ajent(subject: "sub-known", email: "known.person@example.net", name: "Known Person")

    person = User.find_by!(oidc_sub: "sub-known") # tenancy-ok: test reads the person it signed in
    assert_not person.personal_workspace.self_serve?
    assert person.personal_workspace.mcp_servers.create!(name: "outside", url: "https://mcp.example.test/mcp", user: person).persisted?
  end

  test "an email the provider has not confirmed is asked to confirm it first, and nobody is made" do
    sign_in_via_ajent(subject: "sub-new", email: "new.person@example.net", email_verified: false, ordinary: false)

    assert_equal sign_in_path, path
    assert_select ".flash", "Confirm your email first. We sent you a link."
    assert_nil User.find_by(oidc_sub: "sub-new") # tenancy-ok: proving nobody was made
  end
end
