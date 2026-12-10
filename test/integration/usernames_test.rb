require "test_helper"

class UsernamesTest < ActionDispatch::IntegrationTest
  test "a new person's sign-in lands on the username form, filled in from their name, then goes on" do
    get connectors_path
    sign_in_via_ajent email: "operator@example.com"

    assert_equal edit_username_path, path
    assert_select "input[name='user[username]'][value=?]", "testoperator"

    patch username_path, params: { user: { username: " Maya-K " } }
    assert_redirected_to connectors_path
    assert_equal "maya-k", User.find_by!(oidc_sub: "42").username # tenancy-ok: test reads the person it signed in
  end

  test "the form is filled in from their name, offers free usernames to tap, and checks one as it is typed" do
    User.create!(oidc_sub: "other", email: "maya@elsewhere.test", username: "mayaokafor") # tenancy-ok: another person, for the test
    sign_in_via_ajent name: "Maya Okafor"

    assert_select "input[name='user[username]'][value=?]", "maya-okafor"
    assert_select ".handle__status", "✓ Yours"
    assert_equal %w[ @maya @mayao @operator ], css_select(".handle__chip").map(&:text)
    assert_select ".handle__preview", /Invited by Maya Okafor \(@maya-okafor\)/
    assert_select "input[type=submit][value=?]", "Claim @maya-okafor"

    get edit_username_path(username: "MayaOkafor")
    assert_select ".handle__status", "@mayaokafor is taken"
    get edit_username_path(username: "ajent")
    assert_select ".handle__status", "@ajent is kept for Durable Assistants"
  end

  test "a page the app has is no one's username, so a username can later be a page of its own" do
    sign_in_via_ajent

    %w[ workspaces agents connectors ].each do |taken|
      patch username_path, params: { user: { username: taken } }
      assert_response :unprocessable_entity
      assert_select ".field__error", "@#{taken} is kept for Durable Assistants"
    end
    assert_nil User.find_by!(oidc_sub: "42").username # tenancy-ok: test reads the person it signed in

    get edit_username_path(username: "workspaces")
    assert_select ".handle__status", "@workspaces is kept for Durable Assistants"
  end

  test "a username claimed before its page existed still signs in" do
    sign_in_via_ajent
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    person.update_column(:username, "workspaces")
    delete sign_out_path

    sign_in_via_ajent
    assert_equal root_path, path
    assert_equal "workspaces", person.reload.username
  end

  test "the first username claimed gives the starter the browser's time zone; changing it later leaves the zone" do
    sign_in_via_ajent
    assert_select "form input[type=hidden][name=time_zone][data-handle-target=zone]"
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    patch username_path, params: { user: { username: "maya" }, time_zone: "America/Toronto" }
    assert_equal "Eastern Time (US & Canada)", person.agents.sole.time_zone

    patch username_path, params: { user: { username: "maya-k" }, time_zone: "Europe/London" }
    assert_equal "Eastern Time (US & Canada)", person.agents.sole.reload.time_zone
  end

  test "signing up names the starter, and its address follows the new name" do
    sign_in_via_ajent
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    starter = person.agents.sole
    assert_select "label[for=agent_name]", "Your assistant’s name"
    assert_select "input[name='agent[name]'][value=?]", starter.name
    assert_select ".handle__hint", "You can change it later."

    patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco's Helper" } }
    assert_response :see_other
    assert_equal [ "Marco's Helper", "marco-s-helper.maya" ], starter.reload.values_at(:name, :email_name)
    assert_match "You are Marco's Helper,", starter.instructions
  end

  test "a blank name for the starter is refused, and the handle waits for it" do
    sign_in_via_ajent
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    starter_name = person.agents.sole.name

    patch username_path, params: { user: { username: "maya" }, agent: { name: "  " } }
    assert_response :unprocessable_entity
    assert_select ".field__error", "Your assistant’s name can’t be blank"
    assert_select "input[name='user[username]'][value=?]", "maya"
    assert_nil person.reload.username
    assert_equal starter_name, person.agents.sole.name
  end

  test "an address mail has already reached stays when the starter is named" do
    sign_in_via_ajent
    starter = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    address = starter.email_name
    starter.conversation.submissions.create!(request_id: "email:#{starter.id}:made-up@example.test", input_digest: "d", payload_digest: "d",
      definition_digest: "d")

    patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco's Helper" } }
    assert_equal [ "Marco's Helper", address ], starter.reload.values_at(:name, :email_name)
  end

  test "changing the handle later, from Settings, leaves the agent alone" do
    sign_in_via_ajent
    patch username_path, params: { user: { username: "maya" }, agent: { name: "Marco's Helper" } }
    starter = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in

    get edit_username_path
    assert_select "input[name='agent[name]']", false
    patch username_path, params: { user: { username: "maya-k" }, agent: { name: "Someone Else" } }
    assert_response :see_other
    assert_equal [ "Marco's Helper", "marco-s-helper.maya" ], starter.reload.values_at(:name, :email_name)
  end

  test "a zone the browser could not name leaves the starter's own" do
    sign_in_via_ajent
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    starter_zone = person.agents.sole.time_zone

    patch username_path, params: { user: { username: "maya" }, time_zone: "Mars/Olympus" }
    assert_response :see_other
    assert_equal starter_zone, person.agents.sole.reload.time_zone
  end

  test "someone with a username skips the form" do
    sign_in_via_ajent
    patch username_path, params: { user: { username: "maya" } }
    delete sign_out_path

    sign_in_via_ajent
    assert_equal root_path, path
  end

  test "a taken username is refused, whatever its case, and not suggested" do
    User.create!(oidc_sub: "other", email: "operator@elsewhere.test", username: "operator") # tenancy-ok: another person, for the test
    sign_in_via_ajent email: "operator@example.com", name: "Operator"
    assert_select "input[name='user[username]']:not([value])"

    patch username_path, params: { user: { username: "OPERATOR" }, agent: { name: "Marco's Helper" } }
    assert_response :unprocessable_entity
    assert_select ".field__error", "@operator is taken"
    assert_select "input[name='agent[name]'][value=?]", "Marco's Helper"
  end

  test "a username claimed by someone else after it was checked is taken, not an error" do
    sign_in_via_ajent
    racer = User.create!(oidc_sub: "racer") # tenancy-ok: another person, for the test
    claim = -> { racer.update_column(:username, "maya") if username == "maya" && racer.username.nil? }
    User.after_validation claim
    patch username_path, params: { user: { username: "maya" } }

    assert_response :unprocessable_entity
    assert_select ".field__error", "@maya is taken"
  ensure
    User.skip_callback :validation, :after, claim
  end

  test "a reserved username is kept for the install, by its name" do
    sign_in_via_ajent
    with_setting(:app, :name, "Office Helper") do
      get edit_username_path(username: "admin")
      assert_select ".handle__status", "@admin is kept for Office Helper"
      patch username_path, params: { user: { username: "setup" } }
      assert_select ".field__error", "@setup is kept for Office Helper"
    end
  end

  test "reserved and malformed usernames are refused" do
    sign_in_via_ajent
    { "admin" => "@admin is kept for Durable Assistants", "Lanyard" => "@lanyard is kept for Durable Assistants", "-maya" => /letters, digits/,
      "c" => "@c is kept for Durable Assistants", "setup" => "@setup is kept for Durable Assistants", "up" => "@up is kept for Durable Assistants", "sign_in" => /letters, digits/,
      "maya_k" => /letters, digits/, "a" * 31 => /letters, digits/, "maya-" => /letters, digits/ }.each do |username, error|
      patch username_path, params: { user: { username: username } }
      assert_response :unprocessable_entity, username
      assert_select ".field__error", error
    end
  end

  test "Settings links to change it, and the members list shows it" do
    sign_in_via_ajent
    patch username_path, params: { user: { username: "maya" } }

    get settings_account_path
    assert_select "a[href=?]", edit_username_path, "@maya"
    shared = Workspace.make(name: "Team", owner: User.find_by!(username: "maya")) # tenancy-ok: test reads the person it signed in
    get workspace_path(shared)
    assert_select "#memberships .ui-row__detail", /@maya · operator@example.com/
  end

  test "with the install's word list, someone open sign-up let in is held to five characters, and to no spelling of a page the app has" do
    sign_in_via_ajent name: "Maya Okafor"
    self_serve!

    with_word_list do
      { "abcd" => "@abcd is too short. Use 5 characters or more.", "work-spaces" => "@work-spaces isn't available. Try another.",
        "maya--o" => "@maya--o won't work. Use letters, numbers and single hyphens between them, up to 30 characters." }.each do |username, error|
        patch username_path, params: { user: { username: username } }
        assert_response :unprocessable_entity, username
        assert_select ".field__error", error
      end

      get edit_username_path
      assert_equal %w[ @maya-okafor @mayao @operator ], css_select(".handle__chip").map(&:text)
      get edit_username_path(username: "abcd")
      assert_select ".handle__status", "@abcd is too short. Use 5 characters or more."

      patch username_path, params: { user: { username: "mayao" } }
      assert_response :see_other
    end
  end

  test "the install's private word list holds a username; without one, today's rules do" do
    sign_in_via_ajent
    self_serve!

    with_word_list do
      patch username_path, params: { user: { username: "night-p0nt3r" } }
      assert_response :unprocessable_entity
      assert_select ".field__error", "@night-p0nt3r isn't available. Try another."
    end

    patch username_path, params: { user: { username: "night-p0nt3r" } }
    assert_response :see_other
  end

  test "a word list that will not load is reported, and sign-up goes on" do
    sign_in_via_ajent
    self_serve!

    with_setting(:usernames, :dictionary_path, "/nonexistent/words.json") do
      with_setting(:usernames, :dictionary_sha256, "0" * 64) do
        assert_error_reported(TenantUsername::Dictionary::Invalid) do
          patch username_path, params: { user: { username: "mayao" } }
        end
      end
    end
    assert_response :see_other
  end

  test "an install without a word list keeps the shorter usernames, self-serve included" do
    sign_in_via_ajent
    self_serve!
    patch username_path, params: { user: { username: "maya" } }
    assert_response :see_other
  end

  test "no other request is sent to the form, JSON included" do
    sign_in_via_ajent
    get root_path
    assert_response :success
    get conversations_path, as: :json
    assert_response :success
  end

  private
    def self_serve!
      User.find_by!(oidc_sub: "42").personal_workspace.update!(self_serve: true) # tenancy-ok: test reads the person it signed in
    end

    def with_word_list
      Dir.mktmpdir do |directory|
        path = File.join(directory, "words.json")
        File.write(path, private_lists.to_json, perm: 0o600)
        with_setting(:usernames, :dictionary_path, path) do
          with_setting(:usernames, :dictionary_sha256, Digest::SHA256.file(path).hexdigest) { yield }
        end
      end
    end

    # Made-up words, as the word list's own test uses (TenantUsernameTest).
    def private_lists
      { reserved_names: %w[ workshop care-desk ], folded_reservations: %w[ limbro ],
        ldnoobw: [ "vezlop", "zorlek", "fenmir", "ponter", "kelm nor" ], substring_exceptions: %w[ vezlop zorlek fenmir ] }
    end
end
