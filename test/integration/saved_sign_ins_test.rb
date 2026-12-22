require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Saved sign-ins (docs/passwords.md): the install's password manager, shared
# with the agents' one user. The model can list what is shared and ask to use
# one; the person approves each use; the password goes to the sidecar once,
# for the browser, and never into the model's result, the ledger or the logs.
class SavedSignInsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper
  include PassboltTestHelper

  SCREEN_ENTRY = "22222222-2222-4222-8222-222222222222"
  SCREEN_SITE = "https://bank.example/login"
  SCREEN_ALTERNATE = "https://signin.bank.example:8443/path"
  SCREEN_VAULT_USER = "11111111-1111-4111-8111-111111111111"
  OTHER_VAULT_USER = "44444444-4444-4444-8444-444444444444"

  setup do
    install_sidecar_settings
    install_fake_passbolt
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
  end
  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
  end

  test "exact saved sign-in checks metadata and the tracked screen before offering the owner Always" do
    native_screen_vault
    first = begin_exact_sign_in
    assert_equal "screenSignIn", first["status"]
    assert_equal [ [ "list", nil ] ], @vault_requests
    invocation = @conversation.invocations.sole
    assert_not invocation.awaiting_person?
    assert_not_includes first.to_json, SCREEN_ENTRY

    check_exact_sign_in(first)
    assert_equal "waiting", response.parsed_body["status"]
    assert_equal 0, screen_secret_reads
    sign_in_as(@alice)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "waiting", entries: [], more: false }.to_json)
    @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "",
      tool_calls: [ { "id" => invocation.call_id, "name" => invocation.tool_name } ])
    get conversation_path(@conversation)
    assert_select "button", text: "Always allow #{@agent} to fill Bank on https://bank.example"
    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve", always: "saved_sign_in" }
    assert_response :see_other
    assert_equal 1, @agent.saved_sign_in_grants.count
    grant = @agent.saved_sign_in_grants.sole
    assert_equal [ grant.id, @alice.id ], invocation.reload.saved_sign_in_check.values_at("grant", "grantor")

    check_exact_sign_in(begin_exact_sign_in("toolu_again"), call_id: "toolu_again")
    assert_equal "done", response.parsed_body["status"]
    assert_nil @conversation.invocations.find_by!(call_id: "toolu_again").approval
    assert_equal 0, screen_secret_reads

    cleared = begin_exact_sign_in
    assert_not_includes cleared.to_json, SCREEN_VAULT_USER
    redeem_exact_sign_in(cleared)
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    assert_not_includes response.body, SCREEN_VAULT_USER
    assert invocation.reload.result["filled"]
    redeem_exact_sign_in(cleared)
    assert_response :gone
    assert_equal 1, screen_secret_reads
  end

  test "selecting an SSH guest screen revokes a checked retained-screen fill before the vault is read" do
    native_screen_vault
    sign_in_as(@alice)
    @agent.computer.update!(provider: "ssh", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve" }
    assert_response :see_other
    cleared = begin_exact_sign_in
    assert_equal "done", cleared["status"]
    assert_equal 0, screen_secret_reads
    vault_before = @vault_requests.dup

    patch agent_computer_path(@agent), params: { computer: { ssh_guest_screen: "1", ssh_screen_display: ":2", ssh_screen_port: "6082" } }
    assert @agent.computer.reload.guest_screen_selected?
    redeem_exact_sign_in(cleared)
    assert_response :gone
    assert_equal vault_before, @vault_requests, "the old proof cannot read the vault after the screen changes"
  end

  test "an opted-in SSH guest refuses saved fills before vault metadata, approval, or redemption" do
    native_screen_vault
    sign_in_as(@alice)
    @agent.computer.update!(provider: "ssh", ssh_host: "homeserver", ssh_user: "jordan", folder: "/home/jordan/work")
    patch agent_computer_path(@agent), params: { computer: { ssh_guest_screen: "1", ssh_screen_display: ":2", ssh_screen_port: "6082" } }
    assert @agent.computer.reload.guest_screen_selected?

    answers = [ begin_exact_sign_in,
      invoke("sign_in_with_saved_password", { "name" => "Bank", "step" => "security_question" }, call_id: "toolu_question"),
      invoke("sign_in_with_saved_password", { "name" => "Bank", "password_fields" => [ "#password" ] }, call_id: "toolu_fields") ]
    answers.each do |answer|
      assert_equal "done", answer["status"]
      assert_equal true, answer["isError"]
      assert_equal "This machine's browser-user launcher isn't set up.", answer.dig("result", "error")
    end
    assert_empty @vault_requests
    assert_empty @conversation.invocations.where(state: :awaiting_person)
    refute_includes @agent.reload.available_own_tools, Tool::PayByCard
  end

  test "an exact saved sign-in that does not match the tracked screen fails before reading a secret" do
    native_screen_vault
    first = begin_exact_sign_in
    assert_equal "screenSignIn", first["status"]
    check_exact_sign_in(first, target: exact_target.merge("origin" => "https://bank.example:8443"))
    assert_equal "done", response.parsed_body["status"]
    assert response.parsed_body["isError"]
    assert_equal 0, screen_secret_reads
    assert @conversation.invocations.sole.failed?
  end


  test "the same vault item is not Always for a different valid port, item ID or agent" do
    native_screen_vault
    @current_metadata = @current_metadata.merge("uris" => [ "HTTPS://BANK.EXAMPLE:443/login", "https://bank.example:8443/login" ])
    @listed_screen_items = [ @current_metadata ]
    grant_exact_sign_in

    assert_equal "waiting", attested_sign_in("toolu_other_port", target: exact_target.merge("origin" => "https://bank.example:8443"))["status"]
    @screen_entry_id = "33333333-3333-4333-8333-333333333333"
    @current_metadata = @current_metadata.merge("id" => @screen_entry_id)
    @listed_screen_items = [ @current_metadata ]
    assert_equal "waiting", attested_sign_in("toolu_replacement")["status"]

    @screen_entry_id = SCREEN_ENTRY
    @current_metadata = @current_metadata.merge("id" => SCREEN_ENTRY)
    @listed_screen_items = [ @current_metadata ]
    other = @alice.reload.start_agent("Other")
    other.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(other, durable_id: "42")
    assert_equal "waiting", attested_sign_in("toolu_other_agent")["status"]
    assert_equal 0, screen_secret_reads
  end

  test "only the current workspace owner in their own verified session can grant or revoke a saved sign-in" do
    native_screen_vault
    @alice.update!(email: "operator@example.com")
    member = create_user(name: "Member", email: "member@example.com")
    workspace = Workspace.make(name: "Team", owner: @alice)
    workspace.memberships.create!(user: member, role: "member")
    @agent.update!(workspace: workspace)
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    path = conversation_invocation_approval_path(@conversation, invocation)

    sign_in_as(member, email: member.email)
    get path
    assert_select "input[name=always]", count: 0
    post path, params: { decision: "approve", always: "saved_sign_in" }
    assert invocation.reload.awaiting_person?

    watch = @alice.watches.create!(name: "Fictional Watch")
    post path, params: { decision: "approve", always: "saved_sign_in", version: invocation.approval_version },
      headers: { "Authorization" => "Bearer #{watch.token}" }, as: :json
    assert_response :bad_request
    assert invocation.reload.awaiting_person?
    assert_empty @agent.saved_sign_in_grants

    sign_in_as(@alice)
    post path, params: { decision: "approve", always: "saved_sign_in", origin: "https://injected.example", item: "not-the-item" }
    grant = @agent.saved_sign_in_grants.sole
    assert_equal [ @alice.id, @agent.id, workspace.id, SCREEN_ENTRY, "https://bank.example" ],
      [ grant.grantor_id, grant.agent_id, grant.workspace_id, grant.vault_item_id, grant.saved_site_origin ]
    get agent_permissions_path(@agent)
    assert_select "button[aria-label='Revoke Bank on https://bank.example']", count: 1
    revoke = agent_saved_sign_in_grant_path(@agent, grant)

    sign_in_as(member, email: member.email)
    get agent_permissions_path(@agent)
    assert_select "button[aria-label='Revoke Bank on https://bank.example']", count: 0
    delete revoke
    assert_response :forbidden
    assert grant.reload.persisted?
    assert_equal 0, screen_secret_reads

    sign_in_as(@alice)
    delete revoke
    assert_response :see_other
    assert_empty @agent.saved_sign_in_grants
    assert_equal "waiting", attested_sign_in("toolu_after_revoke")["status"]
  end

  test "another account with the owner's address, or the owner's session from before their address changed, cannot revoke a grant" do
    native_screen_vault
    @alice.update!(email: "operator@example.com")
    workspace = Workspace.make(name: "Team", owner: @alice)
    @agent.update!(workspace: workspace)
    grant = grant_exact_sign_in
    revoke = agent_saved_sign_in_grant_path(@agent, grant)
    twin = create_user(name: "Twin", email: @alice.email)
    workspace.memberships.create!(user: twin, role: "member")

    sign_in_as(twin, email: @alice.email)
    delete revoke
    assert_response :forbidden

    sign_in_as(@alice)
    @alice.update!(email: "renamed@example.com")
    delete revoke
    assert_response :forbidden
    assert grant.reload.persisted?
  end

  test "legacy clients, named password fields and security questions keep their ordinary approval" do
    native_screen_vault
    grant_exact_sign_in
    seen = @vault_requests.dup

    assert_equal "waiting", invoke("sign_in_with_saved_password", { "name" => "Bank" }, call_id: "toolu_legacy")["status"]
    [ { "password_fields" => [ "#new", "#confirm" ] }, { "step" => "security_question" } ].each_with_index do |arguments, index|
      assert_equal "waiting", begin_exact_sign_in("toolu_ineligible_#{index}", arguments: { "name" => "Bank", **arguments })["status"]
      assert_nil @conversation.invocations.find_by!(call_id: "toolu_ineligible_#{index}").saved_sign_in_check
    end
    assert_equal seen, @vault_requests
  end

  test "a call to another tool never starts the screen check, even when the sidecar asks for one" do
    native_screen_vault
    post "/agent/invocations", params: invocation_payload(@conversation, tool: "forget_note", arguments: { "key" => "trip" }, call_id: "toolu_note")
      .merge(screenSignIn: true), headers: rails_bearer, as: :json

    assert_equal "waiting", response.parsed_body["status"]
    assert_nil response.parsed_body["challenge"]
    assert_nil @conversation.invocations.find_by!(call_id: "toolu_note").saved_sign_in_check
  end

  test "a pinned card past its time grants no Always and reads nothing from the vault" do
    native_screen_vault
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    seen = @vault_requests.dup

    travel_to invocation.expires_at + 1.second do
      sign_in_as(@alice)
      post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve", always: "saved_sign_in" }
    end

    assert_empty @agent.saved_sign_in_grants
    assert_equal seen, @vault_requests
  end

  test "a changed document or an old callback cannot move an Allow once to a new target" do
    native_screen_vault
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    @conversation.invocations.sole.approve!(by: @alice)
    result = begin_exact_sign_in
    assert_equal "done", result["status"]

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
    [ exact_target.merge("root" => "root/new_loader"), exact_target.merge("tab" => "another-tab"),
      exact_target.merge("frames" => [ "frame/new_loader" ]), exact_target.merge("origin" => "https://signin.bank.example:8443") ].each do |changed|
      redeem_exact_sign_in(result, target: changed)
      assert_response :gone
    end
    assert_equal 0, screen_secret_reads
    redeem_exact_sign_in(result)
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    redeem_exact_sign_in(result)
    assert_response :gone
    assert_equal 1, screen_secret_reads
    assert_empty @agent.saved_sign_in_grants
  end

  test "revocation during the first Always fill withholds the credential without spending it" do
    native_screen_vault
    assert_equal "waiting", attested_sign_in("toolu_once")["status"]
    grant = grant_exact_sign_in
    once = @conversation.invocations.find_by!(call_id: "toolu_once")
    once.approve!(by: @alice)

    cleared = begin_exact_sign_in("toolu_grant")
    @on_screen_read = -> { grant.destroy! }
    redeem_exact_sign_in(cleared, call_id: "toolu_grant")
    assert_response :gone
    assert_not_includes response.body, PASSWORD
    assert_not @conversation.invocations.find_by!(call_id: "toolu_grant").result.key?("filled")
    assert_equal 1, screen_secret_reads

    @on_screen_read = nil
    redeem_exact_sign_in(begin_exact_sign_in("toolu_once"), call_id: "toolu_once")
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    assert_nil once.reload.saved_sign_in_check["grant"]
    assert_equal 2, screen_secret_reads
  end

  test "a different authenticated account on the same vault connection cannot inherit or redeem Always" do
    native_screen_vault
    @agent.update!(passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: PASSPHRASE)
    grant_exact_sign_in
    cleared = attested_sign_in("toolu_original_account")
    assert_equal "done", cleared["status"]

    @vault_user = OTHER_VAULT_USER
    redeem_exact_sign_in(cleared, call_id: "toolu_original_account")
    assert_response :gone
    assert_not_includes response.body, PASSWORD
    assert_not @conversation.invocations.find_by!(call_id: "toolu_original_account").result.key?("filled")
    assert_equal 0, screen_secret_reads

    assert_equal "waiting", attested_sign_in("toolu_new_account")["status"]
    assert_nil @conversation.invocations.find_by!(call_id: "toolu_new_account").saved_sign_in_check["grant"]
    assert_equal 1, @agent.saved_sign_in_grants.count
    assert_equal 0, screen_secret_reads
  end

  test "the account selected in the list must still match the attestation" do
    native_screen_vault
    first = begin_exact_sign_in
    assert_not_includes first.to_json, SCREEN_VAULT_USER
    @vault_user = OTHER_VAULT_USER

    check_exact_sign_in(first)
    assert response.parsed_body["isError"]
    assert @conversation.invocations.sole.failed?
    assert_equal 0, screen_secret_reads
  end

  test "the account is checked again in the secret read login before any secret is requested" do
    native_screen_vault
    grant_exact_sign_in
    cleared = attested_sign_in("toolu_original_account")
    assert_equal "done", cleared["status"]

    @screen_read_vault_user = OTHER_VAULT_USER
    invocation = @conversation.invocations.find_by!(call_id: "toolu_original_account")
    report = assert_error_reported(RuntimeError) { redeem_exact_sign_in(cleared, call_id: "toolu_original_account") }
    assert report.handled
    assert_includes report.error.message, "DurableAssistants::Passbolt::Error"
    assert_equal invocation.id, report.context[:invocation_id]
    assert_not_includes report.inspect, PASSWORD
    assert_response :bad_gateway
    assert_not_includes response.body, PASSWORD
    assert_not invocation.reload.result.key?("filled")
    assert_equal 0, screen_secret_reads
  end

  test "without an authenticated vault account the pinned card only allows once" do
    native_screen_vault
    @vault_user = nil
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    assert_not invocation.saved_sign_in.offer?
    sign_in_as(@alice)
    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve", always: "saved_sign_in" }
    assert invocation.reload.awaiting_person?
    assert_empty @agent.saved_sign_in_grants

    invocation.approve!(by: @alice)
    redeem_exact_sign_in(begin_exact_sign_in)
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    assert invocation.reload.result["filled"]
  end

  test "failure saving an Always grant rolls back the approval and fill" do
    native_screen_vault
    @alice.update!(email: "operator@example.com")
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    agent_id = @agent.id
    failure = ->(grant) { raise ActiveRecord::RecordInvalid.new(grant) if grant.agent_id == agent_id }
    SavedSignInGrant.set_callback(:create, :after, failure)

    assert_raises(ActiveRecord::RecordInvalid) { invocation.saved_sign_in.grant!(by: @alice, verified_email: @alice.email) }
    assert invocation.reload.awaiting_person?
    assert_nil invocation.approval
    assert_nil invocation.saved_sign_in_check["grant"]
    assert_empty @agent.saved_sign_in_grants
    assert_equal 0, screen_secret_reads
  ensure
    SavedSignInGrant.skip_callback(:create, :after, failure) if failure
  end

  test "failure finishing Always rolls back its already persisted grant and binding" do
    native_screen_vault
    @alice.update!(email: "operator@example.com")
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    invocation = @conversation.invocations.sole
    grant_id_at_finish = nil
    failure = ->(record) do
      if record.id == invocation.id && record.succeeded?
        grant_id_at_finish = record.agent.saved_sign_in_grants.find_by(id: record.saved_sign_in_check["grant"])&.id
        raise ActiveRecord::RecordInvalid.new(record)
      end
    end
    Invocation.set_callback(:update, :after, failure)

    assert_raises(ActiveRecord::RecordInvalid) { invocation.saved_sign_in.grant!(by: @alice, verified_email: @alice.email) }
    assert grant_id_at_finish, "the fill finished before it was bound to a persisted grant"
    assert invocation.reload.awaiting_person?
    assert_nil invocation.approval
    assert_nil invocation.saved_sign_in_check["grant"]
    assert_empty @agent.saved_sign_in_grants
    assert_equal 0, screen_secret_reads
  ensure
    Invocation.skip_callback(:update, :after, failure) if failure
  end

  test "an exact grant follows password rotation but does not disclose if revoked during retrieval" do
    native_screen_vault
    grant = grant_exact_sign_in
    @rotated_password = "fictional-rotated-password"
    rotated = attested_sign_in("toolu_rotation")
    redeem_exact_sign_in(rotated, call_id: "toolu_rotation")
    assert_response :ok
    assert_equal @rotated_password, response.parsed_body["password"]
    assert_not_includes rotated.to_json, @rotated_password

    late = attested_sign_in("toolu_late")
    @on_screen_read = -> { grant.destroy! }
    redeem_exact_sign_in(late, call_id: "toolu_late")
    assert_response :gone
    assert_not_includes response.body, @rotated_password
    invocation = @conversation.invocations.find_by!(call_id: "toolu_late")
    assert invocation.succeeded?, "a terminal call is never rewound to an approval"
    assert_not invocation.result.key?("filled")
    assert_equal 2, screen_secret_reads
    redeem_exact_sign_in(late, call_id: "toolu_late")
    assert_response :gone
    assert_equal 2, screen_secret_reads
    assert_equal "waiting", attested_sign_in("toolu_after")["status"]
  end

  test "a revoked vault share or route change during the read is withheld despite an exact grant" do
    native_screen_vault
    grant_exact_sign_in
    late = attested_sign_in("toolu_late")
    @on_screen_read = -> { @agent.workspace.update!(passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: PASSPHRASE) }
    redeem_exact_sign_in(late, call_id: "toolu_late")
    assert_response :gone
    assert_equal 1, screen_secret_reads
    assert_equal "waiting", attested_sign_in("toolu_new_route")["status"]

    @agent.workspace.update!(passbolt_private_key: nil, passbolt_passphrase: nil)
    valid = attested_sign_in("toolu_moved_secret")
    @on_screen_read = -> { @secret_metadata = @current_metadata.merge("id" => "missing-or-replaced") }
    redeem_exact_sign_in(valid, call_id: "toolu_moved_secret")
    assert_response :gone
    assert_equal 2, screen_secret_reads
  end

  test "a replaced owner cannot authorize a pending fill and their grant cannot return" do
    native_screen_vault
    grant = grant_exact_sign_in
    member = create_user(name: "Member", email: "member@example.com")
    membership = @agent.workspace.memberships.create!(user: member, role: "member")
    previous_owner = @agent.workspace.owner_membership
    checked = attested_sign_in("toolu_owner_change")
    @on_screen_read = -> { membership.take_ownership }
    redeem_exact_sign_in(checked, call_id: "toolu_owner_change")
    assert_response :gone
    assert_equal 1, screen_secret_reads
    assert_not @agent.saved_sign_in_grants.exists?(grant.id)
    previous_owner.reload.take_ownership
    assert_equal "waiting", attested_sign_in("toolu_old_owner_returns")["status"]
  end

  test "a capability or screen proof from the wrong transport never reaches the vault" do
    native_screen_vault
    payload = exact_payload("toolu_1").merge(screenSignIn: true)
    post "/agent/invocations", params: payload, headers: rails_bearer(SIDECAR_TOKEN), as: :json
    assert_response :unauthorized
    post "/agent/invocations", params: payload, headers: rails_bearer.merge("X-Forwarded-For" => "198.51.100.7"), as: :json
    assert_response :not_found
    assert_empty @vault_requests
    assert_empty @conversation.invocations
  end

  test "the preflight is private, fresh and bound to exactly one invocation without logging the target" do
    native_screen_vault
    first = begin_exact_sign_in
    assert_equal "no-store", response.headers["Cache-Control"]
    next_call = begin_exact_sign_in("toolu_other")
    target = exact_target.merge("tab" => "private-tab-uuid")
    seen = @vault_requests.dup
    check_exact_sign_in(next_call, target: target)
    assert_response :conflict
    assert_equal seen, @vault_requests
    log = capture_log do
      check_exact_sign_in(first, target: target)
      assert_equal "waiting", response.parsed_body["status"]
    end
    assert_not_includes log, first.fetch("challenge")
    assert_not_includes log, "private-tab-uuid"
    travel Invocation::SavedSignIn::PROOF_WITHIN + 1.second do
      check_exact_sign_in(next_call, call_id: "toolu_other")
      assert response.parsed_body["isError"]
    end
    assert_equal 0, screen_secret_reads
  end

  test "changed exact-vault metadata cannot mint a grant or read a password" do
    native_screen_vault
    assert_equal "waiting", attested_sign_in("toolu_1")["status"]
    @current_metadata = @current_metadata.merge("uris" => [ SCREEN_ALTERNATE ])
    sign_in_as(@alice)
    post conversation_invocation_approval_path(@conversation, @conversation.invocations.sole), params: { decision: "approve", always: "saved_sign_in" }
    assert_response :see_other
    assert @conversation.invocations.sole.failed?
    assert_empty @agent.saved_sign_in_grants
    assert_equal 0, screen_secret_reads
  end

  test "an agent with a screen has the two tools only where the install has a password manager" do
    names = %w[ list_saved_sign_ins sign_in_with_saved_password ask_for_sign_in ]
    assert_equal names, @agent.conversation.tools.map(&:tool_name) & names

    with_setting(:passbolt, :url, nil) { assert_empty @agent.reload.conversation.tools.map(&:tool_name) & names }
    @agent.computer.update!(provider: "local")
    assert_empty @agent.reload.conversation.tools.map(&:tool_name) & names, "no screen, nothing to sign in on"
  end

  test "listing gives names and sites, and the key and passphrase reach the command only in its environment" do
    invoke("list_saved_sign_ins", {})
    perform_enqueued_jobs(only: InvocationCallJob)

    assert_equal({ "signIns" => [ { "name" => "Bank", "site" => "https://bank.example/login" } ] }, invoke("list_saved_sign_ins", {})["result"])
    assert_match "ARGS list resource --column id --column name --column uri --json --mfaMode none", passbolt_calls
    assert_match(/^SERVERADDRESS$/, passbolt_calls)
    assert_match(/^USERPRIVATEKEY$/, passbolt_calls)
    assert_match(/^USERPASSWORD$/, passbolt_calls)
    assert_no_match PASSPHRASE, passbolt_calls
  end

  # A sign-in its own mail or calendar account uses is for the app alone:
  # filled into the same host's webmail, a mailbox's password would send
  # around the forced Bcc and every approval. Matched as the vault finds a
  # name, whatever its case.
  test "a sign-in the agent's own mail account uses is neither listed, filled, nor handed to the sidecar" do
    native_screen_vault
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    invocation = @conversation.invocations.sole
    invocation.approve!(by: @alice)
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    perform_enqueued_jobs(only: InvocationCallJob)
    @agent.create_mail_account!(address: "desk@bank.example", smtp_host: "bank.example", vault_entry: "bank")

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone, "a fill approved before the account took the sign-in gets no password"

    invoke("list_saved_sign_ins", {}, call_id: "toolu_list")
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal({ "signIns" => [] }, invoke("list_saved_sign_ins", {}, call_id: "toolu_list")["result"])

    refused = invoke("sign_in_with_saved_password", { "name" => "BANK" }, call_id: "toolu_2")
    assert_equal "done", refused["status"]
    assert refused["isError"]
    assert_match "belongs to your own mail or calendar account, so it can't be filled in a browser", refused.to_json
    assert_not_includes response.body, PASSWORD
  end

  test "a sign-in the agent's calendar server or linked calendar uses is held back the same way" do
    @agent.create_calendar_server!(url: "https://bank.example/dav/calendars/maya/", vault_entry: "Bank")
    invoke("list_saved_sign_ins", {})
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal({ "signIns" => [] }, invoke("list_saved_sign_ins", {})["result"])

    @agent.calendar_server.destroy!
    @agent.update!(linked_calendar_server: "https://bank.example/dav/", linked_calendar: "family", linked_calendar_entry: "Bank")
    refused = invoke("sign_in_with_saved_password", { "name" => "Bank" }, call_id: "toolu_3")
    assert refused["isError"]
    assert_match "can't be filled in a browser", refused.to_json
  end

  test "the person approves, the sidecar collects the password once, and the model never sees it" do
    native_screen_vault
    log = capture_log do
      assert_equal "waiting", invoke("sign_in_with_saved_password", { "name" => "Bank" })["status"]
      assert_empty passbolt_calls, "nothing is looked up before the person answers"

      invocation = @conversation.invocations.sole
      invocation.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      perform_enqueued_jobs(only: InvocationCallJob)

      done = invoke("sign_in_with_saved_password", { "name" => "Bank" })
      assert_equal({ "status" => "done", "result" => screen_result, "isError" => false, "fill" => true }, done)

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal(screen_password(account: nil), response.parsed_body,
        "an entry with no account line has none")
      assert_equal "no-store", response.headers["Cache-Control"]

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone

      assert_not_includes invocation.reload.attributes.to_json, PASSWORD
      assert_not_includes invoke("sign_in_with_saved_password", { "name" => "Bank" }).to_json, PASSWORD
    end
    assert_match "Sidecar::SignInsController#create", log, "the log was read"
    assert_not_includes log, PASSWORD
  end

  # A site that asks for an account number besides the username (a bank's
  # Account Number, User ID and Password): the vault keeps it as a line
  # "Account: ..." in the entry's encrypted description, and it goes to the
  # sidecar with the password, and nowhere else.
  test "an account line in the entry's description goes to the sidecar with the password, and the model never sees it" do
    remove_fake_passbolt
    install_fake_passbolt(description: "Branch: Main Street\nACCOUNT:   12345  \nAccount: 99999")
    native_screen_vault
    log = capture_log do
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      perform_enqueued_jobs(only: InvocationCallJob)
      done = invoke("sign_in_with_saved_password", { "name" => "Bank" })
      assert_equal screen_result, done["result"]

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal(screen_password(account: "12345"), response.parsed_body,
        "the first account line, its key in any case, its value trimmed")
      assert_no_match "Branch", response.body, "nothing else of the description"

      assert_not_includes @conversation.invocations.sole.reload.attributes.to_json, "12345"
      assert_not_includes invoke("sign_in_with_saved_password", { "name" => "Bank" }).to_json, "12345"
      assert_not_includes DurableAssistants::Passbolt.sign_in(@agent, SCREEN_ENTRY).inspect, "12345"
    end
    assert_not_includes without_uuids(log), "12345"
  end

  # A site's form to set a new password (an API password, say) has a box for it
  # and one to confirm it, and will not save until both match.
  test "the agent can name the password boxes to fill, a confirm box too; the names reach the sidecar and the password stays out of the ledger" do
    native_screen_vault
    arguments = { "name" => "Bank", "password_fields" => [ "#new_password", "#confirm_password" ] }
    log = capture_log do
      assert_equal "waiting", invoke("sign_in_with_saved_password", arguments)["status"], "asked first, as before"
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)

      done = invoke("sign_in_with_saved_password", arguments)
      assert_equal screen_result.merge("passwordFields" => [ "#new_password", "#confirm_password" ]), done["result"]
      assert done["fill"]

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_equal PASSWORD, response.parsed_body["password"]

      assert_not_includes @conversation.invocations.sole.reload.attributes.to_json, PASSWORD
      assert_not_includes invoke("sign_in_with_saved_password", arguments).to_json, PASSWORD
    end
    assert_not_includes log, PASSWORD
  end

  test "a headless browser mapping cannot collect an ordinary saved sign-in" do
    native_screen_vault
    @agent = @alice.start_agent("Avery", email_name: "avery")
    @agent.create_computer!(provider: "local", state: "on")
    @conversation = create_conversation(@agent, durable_id: "13")
    with_setting(:pi_durable, :sandbox_browsers, "999=blake.b, #{@agent.id}=avery-browser") do
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_not invoke("sign_in_with_saved_password", { "name" => "Bank" })["result"].key?("browser")
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone
      assert_no_match(/^ARGS get /, passbolt_calls)
      assert_nil @alice.start_agent("Avery B", email_name: "avery-b").sandbox_browser, "unmapped: never its email name"
      assert_nil Agent.new(id: 999).sandbox_browser, "a name the host's browsers can't have"
    end
  end

  # One browser per agent: with a desktop the person sees, the fill goes to the
  # tab visit_website opened there, never to a sandbox browser nobody looks at.
  test "an agent with a desktop is filled there, even where the install also gives it its own browser" do
    native_screen_vault
    with_setting(:pi_durable, :sandbox_browsers, "#{@agent.id}=avery-browser") do
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal screen_result, invoke("sign_in_with_saved_password", { "name" => "Bank" })["result"]
    end
  end

  test "password boxes are named for the sign-in step only, a few at most" do
    tool = Tool::SignInWithSavedPassword
    assert_empty tool.errors_for("name" => "Bank", "password_fields" => [ "#a", "#b" ])
    assert_not_empty tool.errors_for("name" => "Bank", "password_fields" => [])
    assert_not_empty tool.errors_for("name" => "Bank", "password_fields" => Array.new(5) { "#box#{it}" })

    arguments = { "name" => "Bank", "step" => "security_question", "password_fields" => [ "#a" ] }
    invoke("sign_in_with_saved_password", arguments)
    @conversation.invocations.sole.approve!(by: @alice)
    invoke("sign_in_with_saved_password", arguments)
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal({ "error" => "Approved, but it failed: #{Tool::SignInWithSavedPassword::FIELDS_ON_QUESTION}" }, invoke("sign_in_with_saved_password", arguments)["result"])
  end

  test "a security question's step carries no account" do
    remove_fake_passbolt
    install_fake_passbolt(description: "Account: 12345")
    arguments = { "name" => "Bank", "step" => "security_question" }
    invoke("sign_in_with_saved_password", arguments)
    @conversation.invocations.sole.approve!(by: @alice)
    invoke("sign_in_with_saved_password", arguments)
    perform_enqueued_jobs(only: InvocationCallJob)
    invoke("sign_in_with_saved_password", arguments)

    post "/agent/sign_ins", params: redeem(screen_check: nil), headers: rails_bearer, as: :json
    assert_response :ok
    assert_not_includes response.body, "12345"
  end

  test "a security question's step gives the sidecar the saved answers and no password, once, and the model neither" do
    log = capture_log do
      arguments = { "name" => "Bank", "step" => "security_question" }
      invoke("sign_in_with_saved_password", arguments)
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)

      done = invoke("sign_in_with_saved_password", arguments)
      assert_equal({ "signIn" => "Bank", "site" => "https://bank.example/login", "step" => "security_question" }, done["result"])
      assert done["fill"]

      post "/agent/sign_ins", params: redeem(screen_check: nil), headers: rails_bearer, as: :json
      assert_equal({ "site" => "https://bank.example/login", "answers" => [ { "question" => QUESTION, "answer" => ANSWER } ] }, response.parsed_body)
      post "/agent/sign_ins", params: redeem(screen_check: nil), headers: rails_bearer, as: :json
      assert_response :gone

      assert_not_includes @conversation.invocations.sole.attributes.to_json, ANSWER
      assert_not_includes invoke("sign_in_with_saved_password", arguments).to_json, ANSWER
    end
    assert_not_includes log, ANSWER
    assert_not_includes log, PASSWORD
  end

  test "the sign-in step gives the password and none of the answers" do
    native_screen_vault
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    @conversation.invocations.sole.approve!(by: @alice)
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    perform_enqueued_jobs(only: InvocationCallJob)
    invoke("sign_in_with_saved_password", { "name" => "Bank" })

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :ok
    assert_not_includes response.body, ANSWER
  end

  test "a denied, unapproved or stale call has no password to collect" do
    native_screen_vault
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone

    @conversation.invocations.sole.approve!(by: @alice)
    invoke("sign_in_with_saved_password", { "name" => "Bank" })
    perform_enqueued_jobs(only: InvocationCallJob)
    travel Tool::SignInWithSavedPassword::FILL_WITHIN + 1.minute do
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone
    end

    post "/agent/sign_ins", params: redeem, headers: rails_bearer(SIDECAR_TOKEN), as: :json
    assert_response :unauthorized
  end

  test "ordinary screen sign-in refuses a legacy or unverified callback before reading a secret" do
    native_screen_vault
    approve_sign_in
    unverified = redeem(screen_check: nil)
    [ unverified, unverified.merge(origin: SCREEN_SITE, resourceId: SCREEN_ENTRY), unverified.merge(screenCheck: true) ].each do |payload|
      post "/agent/sign_ins", params: payload, headers: rails_bearer, as: :json
      assert_response :gone
    end
    assert_equal [ [ "list", nil ] ], @vault_requests
    assert_not @conversation.invocations.sole.reload.result.key?("filled")
  end

  test "ordinary screen sign-in makes no secret read if the same item changes origin after the metadata list" do
    native_screen_vault
    approve_sign_in
    @current_metadata = @current_metadata.merge("uris" => [ "https://bank.example:8443/login" ])

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_equal 0, screen_secret_reads, "the credential must not be read before checking the changed origin"
    assert_response :gone
    assert_equal [ [ "list", nil ], [ "metadata", SCREEN_ENTRY ] ], @vault_requests
    assert_not @conversation.invocations.sole.reload.result.key?("filled")
  end

  test "ordinary screen sign-in reads nothing if the approved screen has been held" do
    native_screen_vault
    approve_sign_in
    @agent.computer.hold!

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
    assert_equal [ [ "list", nil ] ], @vault_requests
  end

  test "ordinary screen sign-in refuses renamed, replaced or no longer shared items without fallback" do
    native_screen_vault
    approve_sign_in
    approved = @current_metadata
    [ approved.merge("name" => "Other"), approved.merge("id" => "replacement"), nil ].each do |current|
      @current_metadata = current
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response(current ? :gone : :bad_gateway)
      assert_equal 0, screen_secret_reads
    end
    assert_equal [ [ "list", nil ], *Array.new(3, [ "metadata", SCREEN_ENTRY ]) ], @vault_requests
    assert_not @conversation.invocations.sole.reload.result.key?("filled")
  end

  test "ordinary screen sign-in hands the authorized item's sites to the sidecar once and only on the original scope" do
    native_screen_vault
    @agent.workspace.update!(passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: PASSPHRASE)
    approve_sign_in
    scope = redeem
    post "/agent/sign_ins", params: scope.merge(taskId: "different"), headers: rails_bearer, as: :json
    assert_response :not_found
    assert_equal 0, screen_secret_reads

    post "/agent/sign_ins", params: scope.merge(origin: "https://elsewhere.example", resourceId: "not-the-approved-item"), headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal [ SCREEN_SITE, SCREEN_ALTERNATE ], response.parsed_body["sites"]
    assert_equal PASSWORD, response.parsed_body["password"]
    assert_not_includes response.body, SCREEN_ENTRY
    assert_equal "no-store", response.headers["Cache-Control"]
    post "/agent/sign_ins", params: scope, headers: rails_bearer, as: :json
    assert_response :gone
    assert_equal [ [ "list", nil ], [ "metadata", SCREEN_ENTRY ], [ "screen-read", SCREEN_ENTRY ] ], @vault_requests
    assert_empty passbolt_calls
  end

  test "ordinary screen sign-in suppresses the secret when the vault changes its origin during the read" do
    native_screen_vault
    approve_sign_in
    @on_screen_read = -> { @current_metadata = @current_metadata.merge("uris" => [ "https://bank.example:8443/login" ]) }

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_equal 1, screen_secret_reads, "the fresh exact metadata was valid before the change"
    assert_response :gone
    assert_not_includes response.body, PASSWORD
    assert_not @conversation.invocations.sole.reload.result.key?("filled")
  end

  {
    "the agent's vault user is replaced" => [ Agent, { passbolt_passphrase: "replacement-fictional-passphrase" } ],
    "the agent falls back to an identical workspace user" => [ Agent, { passbolt_private_key: nil, passbolt_passphrase: nil } ],
    "the workspace falls back to an identical install server" => [ Workspace, { passbolt_url: nil }, true ],
    "the workspace falls back to an identical install user" => [ Workspace, { passbolt_private_key: nil, passbolt_passphrase: nil } ]
  }.each do |change, (owner, attributes, own_server)|
    test "ordinary screen sign-in withholds the secret when #{change} during screen-read" do
      native_screen_vault
      credentials = { passbolt_private_key: PRIVATE_KEY, passbolt_passphrase: PASSPHRASE }
      workspace = @agent.workspace
      workspace.update!(passbolt_url: (DurableAssistants::Passbolt.url if own_server), **credentials)
      @agent.update!(**credentials) if owner == Agent
      id = owner == Agent ? @agent.id : workspace.id
      approve_sign_in
      @on_screen_read = -> { owner.find(id).update!(attributes) }

      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json

      assert_equal [ [ "list", nil ], [ "metadata", SCREEN_ENTRY ], [ "screen-read", SCREEN_ENTRY ] ], @vault_requests
      assert_equal 410, response.status
      assert_not_includes response.body, PASSWORD
      assert_not @conversation.invocations.sole.reload.result.key?("filled")
    end
  end

  test "ordinary screen sign-in suppresses a secret response for a different ID or name" do
    native_screen_vault
    approve_sign_in
    [ { "id" => "other-item" }, { "name" => "Other" } ].each do |changed|
      @secret_metadata = @current_metadata.merge(changed)
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone
      assert_not_includes response.body, PASSWORD
    end
    assert_equal 2, screen_secret_reads
    assert_not @conversation.invocations.sole.reload.result.key?("filled")
  end

  test "ordinary screen sign-in fails closed on the HTTP CLI without a metadata-only operation" do
    approve_sign_in
    done = invoke("sign_in_with_saved_password", { "name" => "Bank" })
    assert done["isError"]
    assert_match(/cannot do that/, done.dig("result", "error"))
    assert_empty passbolt_calls
  end

  test "ordinary screen sign-in cannot switch an approved HTTPS item to the HTTP CLI" do
    native_screen_vault
    approve_sign_in
    with_setting(:passbolt, :url, "http://passwords.example") do
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :bad_gateway
      assert_match(/cannot do that/, response.parsed_body["message"])
    end
    assert_equal 0, screen_secret_reads
    assert_empty passbolt_calls
  end

  test "a password manager that fails or answers too late leaves the approval to collect again, once" do
    native_screen_vault
    approve_sign_in
    @on_screen_read = -> { raise DurableAssistants::Passbolt::Error, "password manager unavailable" }
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :bad_gateway
    assert_not @conversation.invocations.sole.result.key?("filled"), "a failure spends nothing"

    @on_screen_read = -> { travel Tool::SignInWithSavedPassword::FETCH_WITHIN + 1.second }
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone, "an answer later than the sidecar waits is not handed over"

    @on_screen_read = nil
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
  end

  test "of two collections at once only one gets the password" do
    native_screen_vault
    approve_sign_in
    invocation = @conversation.invocations.sole
    other = nil
    @on_screen_read = -> { @on_screen_read = nil; other = Invocation.find(invocation.id).redeem_sign_in(screen_check: "exact-origin-v1") }
    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_equal PASSWORD, other&.password, "the one asked while the first was fetching"
    assert_response :gone
  end

  test "a second approval checks fresh metadata before reading the exact entry again" do
    native_screen_vault
    %w[ toolu_1 toolu_2 ].each do |call_id|
      invoke("sign_in_with_saved_password", { "name" => "Bank" }, call_id:)
      @conversation.invocations.find_by!(call_id:).approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" }, call_id:)
      perform_enqueued_jobs(only: InvocationCallJob)
      @vault_requests.clear
      post "/agent/sign_ins", params: redeem(call_id:), headers: rails_bearer, as: :json
      assert_equal PASSWORD, response.parsed_body["password"]
      assert_equal [ [ "metadata", SCREEN_ENTRY ], [ "screen-read", SCREEN_ENTRY ] ], @vault_requests
    end
  end

  # Under Approve everything a saved sign-in is used unasked. A fill that needed no card is redeemed only while its own workspace still approves everything, read again
  # at fill time; no stored flag, no new grant.
  test "where its workspace approves everything a checked screen sign-in fills with no card" do
    native_screen_vault
    @agent.workspace.update!(approval_policy: "everything")

    check_exact_sign_in(begin_exact_sign_in)
    assert_equal "done", response.parsed_body["status"]
    invocation = @conversation.invocations.sole
    assert_nil invocation.approval, "no card"
    assert_nil invocation.saved_sign_in_check["grant"], "and no grant"

    cleared = begin_exact_sign_in
    redeem_exact_sign_in(cleared)
    assert_response :ok
    assert_equal PASSWORD, response.parsed_body["password"]
    redeem_exact_sign_in(cleared)
    assert_response :gone, "once"
    assert_equal 1, screen_secret_reads
  end

  test "a fill that needed no card is refused when its workspace stops approving everything before the fill" do
    native_screen_vault
    @agent.workspace.update!(approval_policy: "everything")
    check_exact_sign_in(begin_exact_sign_in)
    assert_equal "done", response.parsed_body["status"]
    cleared = begin_exact_sign_in

    @agent.workspace.update!(approval_policy: "others")
    redeem_exact_sign_in(cleared)
    assert_response :gone
    assert_equal 0, screen_secret_reads, "the vault is never read"
  end

  test "another workspace that approves everything clears nothing here: the fill waits for a card and gives no password" do
    native_screen_vault
    elsewhere = Workspace.create!(name: "Elsewhere", approval_policy: "everything")
    elsewhere.memberships.create!(user: @alice, role: "owner")
    create_user(name: "Robin").personal_workspace.update!(approval_policy: "everything")

    check_exact_sign_in(begin_exact_sign_in)
    assert_equal "waiting", response.parsed_body["status"]
    assert @conversation.invocations.sole.awaiting_person?

    post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
    assert_response :gone
    assert_equal 0, screen_secret_reads
  end

  # Approve everything covers the workspace's own saved sign-ins, not an assignee using the
  # owner's; an assigned agent's fill keeps its card, which only the owner answers (Tool::VaultUse#approver).
  test "an assigned agent's fill still waits for the owner's card where its workspace approves everything" do
    native_screen_vault
    @agent.workspace.update!(approval_policy: "everything")
    robin = create_user(name: "Robin")
    @agent.update_columns(assignee_id: robin.id)

    check_exact_sign_in(begin_exact_sign_in)
    assert_equal "waiting", response.parsed_body["status"]
    invocation = @conversation.invocations.sole
    assert invocation.awaiting_person?
    assert invocation.approvable_by?(@alice)
    assert_not invocation.approvable_by?(robin)
    assert_equal 0, screen_secret_reads
  end

  test "a fill that needed no card is refused when its agent is assigned before the fill" do
    native_screen_vault
    @agent.workspace.update!(approval_policy: "everything")
    check_exact_sign_in(begin_exact_sign_in)
    assert_equal "done", response.parsed_body["status"]
    cleared = begin_exact_sign_in

    @agent.update_columns(assignee_id: create_user(name: "Robin").id)
    redeem_exact_sign_in(cleared)
    assert_response :gone
    assert_equal 0, screen_secret_reads, "the vault is never read"
  end

  test "where its workspace approves everything a security question is answered with no card, and not once it stops" do
    arguments = { "name" => "Bank", "step" => "security_question" }
    @agent.workspace.update!(approval_policy: "everything")
    invoke("sign_in_with_saved_password", arguments)
    assert_not @conversation.invocations.sole.awaiting_person?, "no card"
    perform_enqueued_jobs(only: InvocationCallJob)
    invoke("sign_in_with_saved_password", arguments)

    @agent.workspace.update!(approval_policy: "others")
    post "/agent/sign_ins", params: redeem(screen_check: nil), headers: rails_bearer, as: :json
    assert_response :gone
    @agent.workspace.update!(approval_policy: "everything")
    post "/agent/sign_ins", params: redeem(screen_check: nil), headers: rails_bearer, as: :json
    assert_response :ok
  end

  test "on an install that allows everything no password can be collected before approval" do
    with_setting(:app, :approvals, "allow") do
      assert_equal "waiting", invoke("sign_in_with_saved_password", { "name" => "Bank" })["status"]
      post "/agent/sign_ins", params: redeem, headers: rails_bearer, as: :json
      assert_response :gone
    end
  end

  test "a key whose newlines came escaped, as Kamal passes a multi-line secret, reaches the command armored again" do
    Rails.application.config.x.passbolt[:private_key] = PRIVATE_KEY.gsub("\n", "\\n")
    invoke("list_saved_sign_ins", {})
    perform_enqueued_jobs(only: InvocationCallJob)

    assert_match "KEY LINES 3", passbolt_calls
  end

  test "an unknown name or a failing password manager is a refusal that carries no secret" do
    native_screen_vault
    invoke("sign_in_with_saved_password", { "name" => "Elsewhere" }, call_id: "toolu_a")
    @conversation.invocations.sole.approve!(by: @alice)
    invoke("sign_in_with_saved_password", { "name" => "Elsewhere" }, call_id: "toolu_a")
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal({ "error" => "Approved, but it failed: Nothing called Elsewhere is shared with the agents." },
      invoke("sign_in_with_saved_password", { "name" => "Elsewhere" }, call_id: "toolu_a")["result"])

    remove_fake_passbolt
    install_fake_passbolt(fail: true)
    invoke("list_saved_sign_ins", {}, call_id: "toolu_b")
    perform_enqueued_jobs(only: InvocationCallJob)
    refused = invoke("list_saved_sign_ins", {}, call_id: "toolu_b")
    assert_equal({ "error" => "The password manager could not be reached." }, refused["result"])
  end

  test "asked for a sign-in, the person types it into their page; it goes to the vault, and the agent learns only that it was saved" do
    arguments = { "name" => "Library", "site" => "https://library.example/login", "why" => "To renew your books." }
    sign_in_as(@alice)
    log = capture_log do
      assert_equal "waiting", invoke("ask_for_sign_in", arguments)["status"]
      invocation = @conversation.invocations.sole

      card = Nokogiri::HTML(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: invocation }))
      action = conversation_invocation_sign_in_path(@conversation, invocation)
      hints = "[autocomplete=off][data-1p-ignore=true][data-lpignore=true][data-bwignore=true][data-form-type=other]"
      inputs = [ 'input[name="sign_in[username]"][type=text]', 'input[name="sign_in[password]"][type=password]' ]
      selectors = inputs.map { |input| "#{input}#{hints}" }
      form = card.at_css("form[action='#{action}']")
      assert_equal 2, form.css(selectors.join(", ")).size, "both secure sign-in inputs carry password-manager hints"
      assert_match "To renew your books.", card.text

      # Its own page, which the line above the box links to, has the same form.
      get approval_path(invocation)
      selectors.each do |selector|
        assert_select "form[action=?] #{selector}", action, count: 1
      end

      post conversation_invocation_sign_in_path(@conversation, invocation), params: { sign_in: { username: "maya", password: "" } }
      assert invocation.reload.awaiting_person?, "a blank password saves nothing"

      post conversation_invocation_sign_in_path(@conversation, invocation), params: { sign_in: { username: "maya", password: PASSWORD } }
      assert_redirected_to conversation_path(@conversation)
      assert_match %(SAVE INPUT {"name":"Library","uri":"https://library.example/login","username":"maya","password":"#{PASSWORD}"}), passbolt_calls
      assert_match(/^SAVE ARGS $/, passbolt_calls, "the password goes on standard input, never in the arguments")

      done = invoke("ask_for_sign_in", arguments)
      assert_equal({ "status" => "done", "result" => { "saved" => "Library", "site" => "https://library.example/login" }, "isError" => false }, done)
      assert_not_includes invocation.reload.attributes.to_json, PASSWORD
      assert_not_includes Approval.where(invocation: invocation).to_a.to_json, PASSWORD # tenancy-ok: reached through the invocation

      post conversation_invocation_sign_in_path(@conversation, invocation), params: { sign_in: { username: "x", password: "y" } }
      assert_equal "That request has already been answered or has expired.", flash[:alert]
    end
    assert_match "SignInsController#create", log, "the log was read"
    assert_not_includes log, PASSWORD
  end

  test "a sign-in typed into a card that doesn't ask for one is refused before anything reaches the vault" do
    sign_in_as(@alice)
    @agent.memory_lines.remember("old", "x")
    invoke("forget_note", { "key" => "old" }, call_id: "toolu_note")
    approval = @conversation.invocations.find_by!(call_id: "toolu_note")
    post conversation_invocation_sign_in_path(@conversation, approval), params: { sign_in: { username: "maya", password: PASSWORD } }
    assert_equal "That request has already been answered or has expired.", flash[:alert]
    assert approval.reload.awaiting_person?

    invoke("ask_for_sign_in", { "name" => "Library", "site" => "https://library.example/login" }, call_id: "toolu_sign_in")
    asked = @conversation.invocations.find_by!(call_id: "toolu_sign_in")
    @agent.update!(disabled_tools: [ "ask_for_sign_in" ])
    post conversation_invocation_sign_in_path(@conversation, asked), params: { sign_in: { username: "maya", password: PASSWORD } }
    assert_equal "That request has already been answered or has expired.", flash[:alert]
    assert asked.reload.awaiting_person?

    assert_no_match(/^SAVE /, passbolt_calls, "nothing was written to the vault")
  end

  test "a name already saved updates in place keeping sharing and shows updating copy on the form" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "Library", "site" => "https://library.example/" }, call_id: "toolu_new")
    new_invocation = @conversation.invocations.find_by!(call_id: "toolu_new")
    new_card = Nokogiri::HTML(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: new_invocation }))
    assert_not_includes new_card.text, "Updating your saved sign-in for"

    invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" }, call_id: "toolu_existing")
    invocation = @conversation.invocations.find_by!(call_id: "toolu_existing")
    card = Nokogiri::HTML(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: }))
    assert_includes card.text, "Updating your saved sign-in for bank"

    get approval_path(invocation)
    assert_includes response.body, "Updating your saved sign-in for bank"

    assert_no_error_reported do
      post conversation_invocation_sign_in_path(@conversation, invocation),
        params: { sign_in: { username: "maya-updated", password: PASSWORD } }
    end
    assert_redirected_to conversation_path(@conversation)
    assert_match(/^SAVE ARGS update$/, passbolt_calls)
    assert_match %(SAVE INPUT {"id":"7f0c","username":"maya-updated","password":"#{PASSWORD}"}), passbolt_calls
    assert_no_match(/^SAVE ARGS $/, passbolt_calls)
    assert invocation.reload.approved?

    done = invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" }, call_id: "toolu_existing")
    assert_equal({ "status" => "done", "result" => { "saved" => "bank", "site" => "https://bank.example/" }, "isError" => false }, done)
  end

  test "declining a sign-in request tells the agent so and writes nothing" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" })
    invocation = @conversation.invocations.sole

    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve" }
    assert invocation.reload.awaiting_person?, "a sign-in is approved only by saving it"

    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "deny" }
    assert invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" })["isError"]
    assert_no_match(/^SAVE /, passbolt_calls)
  end

  test "a failed passbolt-save update reports once with operation update and exit status" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" })
    invocation = @conversation.invocations.sole
    fail_passbolt_save!

    reports = capture_error_reports do
      post conversation_invocation_sign_in_path(@conversation, invocation),
        params: { sign_in: { username: "maya-secret-user", password: PASSWORD } }
    end

    assert_equal 1, reports.size
    report = reports.sole
    assert report.handled
    assert_equal({ invocation_id: invocation.id, operation: "update", exit_status: 1 }, report.context.except(:rails, :controller, :job))
    [ "maya-secret-user", PASSWORD ].each { assert_not_includes report.inspect, it }
    assert invocation.reload.awaiting_person?
  end

  test "an ambiguous existing name refuses update and reports ambiguous_name; a failing vault lookup still renders the card" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" })
    invocation = @conversation.invocations.sole
    Rails.application.config.x.passbolt[:url] = "https://vault.example.test"
    install_fake_native_vault do |operation, *|
      operation == "list" ? [ { "id" => "7f0c", "name" => "Bank", "uri" => "https://bank.example" },
        { "id" => "8a1d", "name" => "bank", "uri" => "https://bank.example" } ] : {}
    end

    reports = capture_error_reports do
      post conversation_invocation_sign_in_path(@conversation, invocation),
        params: { sign_in: { username: "maya-secret-user", password: PASSWORD } }
    end
    assert_equal 1, reports.size
    assert_equal({ invocation_id: invocation.id, operation: "update", reason: "ambiguous_name" },
      reports.sole.context.except(:rails, :controller, :job))
    assert_match "More than one item", flash[:alert]
    assert_no_match(/^SAVE ARGS/, passbolt_calls)

    install_fake_native_vault { |*| raise DurableAssistants::Passbolt::Error, "down" }
    assert_no_error_reported do
      card = Nokogiri::HTML(ApplicationController.render(partial: "invocations/invocation", locals: { invocation: }))
      assert_includes card.text, "Save a sign-in for"
      assert_not_includes card.text, "Updating your saved sign-in for"
    end
  end

  test "a reserved sign-in name is refused by ask_for_sign_in, saved_sign_in_exists?, and SignInsController#create" do
    sign_in_as(@alice)
    # Create an open ask_for_sign_in card first, then mark the name reserved (as if reserved later or replayed).
    invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" }, call_id: "toolu_pre_reserved")
    open_invocation = @conversation.invocations.find_by!(call_id: "toolu_pre_reserved")
    @agent.workspace.update!(campfire_vault_entry: "Bank")

    # 1. Tool::AskForSignIn refuses a reserved name before any card is shown.
    refused = invoke("ask_for_sign_in", { "name" => "bank", "site" => "https://bank.example/" }, call_id: "toolu_reserved")
    assert_equal "done", refused["status"]
    assert refused["isError"]
    assert_match "saved from a chat card", refused.to_json
    assert_not @conversation.invocations.find_by!(call_id: "toolu_reserved").awaiting_person?

    # 2. saved_sign_in_exists? returns false without calling Passbolt.
    File.write(@passbolt_calls, "")
    assert_not open_invocation.saved_sign_in_exists?
    assert_equal "", passbolt_calls

    # 3. SignInsController#create refuses before touching Passbolt and reports closed safe context once.
    reports = capture_error_reports do
      post conversation_invocation_sign_in_path(@conversation, open_invocation),
        params: { sign_in: { username: "maya-secret-user", password: PASSWORD } }
    end
    assert_equal "", passbolt_calls
    assert_equal 1, reports.size
    report = reports.sole
    assert report.handled
    assert_equal({ invocation_id: open_invocation.id, operation: "update", reason: "reserved_name" },
      report.context.except(:rails, :controller, :job))
    [ "bank", "Bank", "maya-secret-user", PASSWORD ].each { assert_not_includes report.inspect, it }
    assert_match "saved from a chat card", flash[:alert]
    assert open_invocation.reload.awaiting_person?
  end

  test "a failed https save reports once with closed safe native context" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "Library", "site" => "https://library.example/" })
    invocation = @conversation.invocations.sole
    Rails.application.config.x.passbolt[:url] = "https://vault.example.test"
    original_dlopen = Fiddle.method(:dlopen)
    original_function_new = Fiddle::Function.method(:new)
    fake_handle = { "ProductVaultRead" => Object.new }
    fake_function = Struct.new(:code) { def call(*) = code }.new(-1)
    Fiddle.define_singleton_method(:dlopen) { |_| fake_handle }
    Fiddle::Function.define_singleton_method(:new) { |*| fake_function }

    reports = capture_error_reports do
      post conversation_invocation_sign_in_path(@conversation, invocation),
        params: { sign_in: { username: "maya-secret-user", password: PASSWORD } }
    end

    assert_equal 1, reports.size
    report = reports.sole
    assert report.handled
    assert_instance_of RuntimeError, report.error
    assert_equal(
      { invocation_id: invocation.id, operation: "list", error_class: "DurableAssistants::Passbolt::Native::BadReply", return_length: -1 },
      report.context.except(:rails, :controller, :job)
    )
    [ "maya-secret-user", PASSWORD, PRIVATE_KEY, PASSPHRASE, "vault.example.test" ].each do |marker|
      assert_not_includes report.inspect, marker
    end
    assert invocation.reload.awaiting_person?
  ensure
    Fiddle.define_singleton_method(:dlopen, original_dlopen)
    Fiddle::Function.define_singleton_method(:new, original_function_new)
  end

  test "a failed passbolt-save command reports once with operation and exit status" do
    sign_in_as(@alice)
    invoke("ask_for_sign_in", { "name" => "Library", "site" => "https://library.example/" })
    invocation = @conversation.invocations.sole
    fail_passbolt_save!

    reports = capture_error_reports do
      post conversation_invocation_sign_in_path(@conversation, invocation),
        params: { sign_in: { username: "maya-secret-user", password: PASSWORD } }
    end

    assert_equal 1, reports.size
    report = reports.sole
    assert report.handled
    assert_equal({ invocation_id: invocation.id, operation: "save", exit_status: 1 }, report.context.except(:rails, :controller, :job))
    [ "maya-secret-user", PASSWORD ].each { assert_not_includes report.inspect, it }
    assert invocation.reload.awaiting_person?
  end

  test "another person cannot answer the request" do
    invoke("ask_for_sign_in", { "name" => "Library", "site" => "https://library.example/" })
    sign_in_as(create_user(name: "Mallory"), email: "member@example.com")
    post conversation_invocation_sign_in_path(@conversation, @conversation.invocations.sole), params: { sign_in: { username: "u", password: "p" } }
    assert_response :not_found
    assert_no_match "SAVE", passbolt_calls
  end

  test "an agent with its own Passbolt user reads and saves as that user, its key a pair, kept encrypted; another agent stays the shared user" do
    @agent.update!(passbolt_private_key: "-----BEGIN PGP PRIVATE KEY BLOCK-----\njordan\n-----END PGP PRIVATE KEY BLOCK-----",
      passbolt_passphrase: "jordan-own-passphrase")
    assert_no_match "jordan-own-passphrase", Agent.connection.select_value("SELECT passbolt_passphrase FROM agents WHERE id = #{@agent.id}")
    DurableAssistants::Passbolt.sign_ins(@agent)
    assert_equal [ "AS another user" ], passbolt_calls.lines.grep(/^AS /).map(&:strip)

    other = @alice.start_agent("Casey")
    DurableAssistants::Passbolt.sign_ins(other)
    @agent.update!(passbolt_passphrase: nil)
    DurableAssistants::Passbolt.sign_ins(@agent)
    assert_equal [ "AS another user", "AS the shared user", "AS the shared user" ], passbolt_calls.lines.grep(/^AS /).map(&:strip),
      "half a pair is no key of its own"

    with_setting(:passbolt, :private_key, nil) do
      assert_not DurableAssistants::Passbolt.configured?(other)
      @agent.update!(passbolt_passphrase: "jordan-own-passphrase")
      assert DurableAssistants::Passbolt.configured?(@agent), "an agent's own user needs no shared one"
      assert_includes @agent.reload.conversation.tools.map(&:tool_name), "list_saved_sign_ins"
    end
  end

  test "the app reaches the vault inside the host: by default the accessory's container, never the public address" do
    with_setting(:passbolt, :url, nil) do
      with_kamal(container: "acme-web-production-6f1c2a", destination: "production", version: "6f1c2a") do
        assert_equal "http://acme-passbolt", DurableAssistants::Passbolt.url
      end
      with_kamal(container: "my-assistants-job-6f1c2a", destination: nil, version: "6f1c2a") do
        assert_equal "http://my-assistants-passbolt", DurableAssistants::Passbolt.url, "a service with a dash, no destination"
      end
      with_kamal(container: nil, destination: nil, version: nil) do
        assert_nil DurableAssistants::Passbolt.url, "outside Kamal there is no default"
        assert_not DurableAssistants::Passbolt.configured?(@agent)
      end
    end
    with_kamal(container: "acme-web-production-6f1c2a", destination: "production", version: "6f1c2a") do
      assert_equal "http://passwords.example", DurableAssistants::Passbolt.url, "a setting wins"
    end
  end

  # The computer is a remote machine off the host's network: it gets one
  # password, typed into its browser, and nothing that reaches the vault.
  test "nothing on the computer side, nor the sidecar, needs the vault" do
    computer = %w[ Dockerfile.agent agent/sprite-relay.mjs ] + Dir[Rails.root.join("agent/guest/**/*")].select { File.file?(it) }
    sidecar = Dir[Rails.root.join("agent/*.mjs")] + %w[ bin/agent bin/agent-container ]
    (computer + sidecar).each do |path|
      assert_no_match(/passbolt|USERPRIVATEKEY|USERPASSWORD|SERVERADDRESS/i, Rails.root.join(path).read, "#{path} mentions the vault")
    end
    assert_no_match(/PASSBOLT/, Rails.root.join("bin/agent").read, "the sidecar is never handed the vault's settings")
  end

  private
    # Admission knows the test's two addresses; the person is found by subject.
    def sign_in_as(user, email: "operator@example.com") = sign_in_via_ajent(subject: user.oidc_sub, email: email, name: user.name)

    def begin_exact_sign_in(call_id = "toolu_1", arguments: { "name" => "Bank" })
      post "/agent/invocations", params: exact_payload(call_id, arguments:).merge(screenSignIn: true), headers: rails_bearer, as: :json
      response.parsed_body
    end

    def check_exact_sign_in(first, call_id: "toolu_1", target: exact_target)
      post "/agent/invocations", params: exact_payload(call_id).merge(screenSignIn: true, screenProof: first["challenge"], screenTarget: target,
        screenCheck: first["screenCheck"]), headers: rails_bearer, as: :json
    end

    def attested_sign_in(call_id, target: exact_target)
      check_exact_sign_in(begin_exact_sign_in(call_id), call_id:, target:)
      response.parsed_body
    end

    def grant_exact_sign_in
      call_id = "toolu_grant"
      assert_equal "waiting", attested_sign_in(call_id)["status"]
      sign_in_as(@alice)
      post conversation_invocation_approval_path(@conversation, @conversation.invocations.find_by!(call_id: call_id)),
        params: { decision: "approve", always: "saved_sign_in" }
      assert_response :see_other
      @agent.saved_sign_in_grants.sole
    end

    def redeem_exact_sign_in(result, call_id: "toolu_1", target: exact_target)
      post "/agent/sign_ins", params: redeem(call_id:).merge(screenProof: result.fetch("screenProof"), screenTarget: target), headers: rails_bearer, as: :json
    end

    def exact_target = { "origin" => "https://bank.example", "tab" => "tab", "root" => "root/loader", "frames" => [ "root/loader" ] }

    def exact_payload(call_id, arguments: { "name" => "Bank" })
      invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments:, call_id:)
    end

    def invoke(tool, arguments, call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id),
        headers: rails_bearer, as: :json
      response.parsed_body
    end

    def approve_sign_in
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      @conversation.invocations.sole.approve!(by: @alice)
      invoke("sign_in_with_saved_password", { "name" => "Bank" })
      perform_enqueued_jobs(only: InvocationCallJob)
    end

    def native_screen_vault
      Rails.application.config.x.passbolt[:url] = "https://passwords.example"
      @vault_requests = []
      @current_metadata = { "id" => SCREEN_ENTRY, "name" => "Bank", "uri" => SCREEN_SITE, "uris" => [ SCREEN_SITE, SCREEN_ALTERNATE ] }
      @listed_screen_items = [ @current_metadata ]
      @screen_entry_id = SCREEN_ENTRY
      @vault_user = SCREEN_VAULT_USER
      install_fake_native_vault do |operation, id, answers, include_vault_user: false, expected_vault_user: nil|
        if operation == "screen-read" && expected_vault_user && expected_vault_user != (@screen_read_vault_user || @vault_user)
          raise DurableAssistants::Passbolt::Error, "The password manager could not be reached."
        end

        @vault_requests << [ operation, id ]
        case operation
        when "list"
          include_vault_user ? @listed_screen_items.map { |item| item.merge("vault_user_id" => @vault_user) } : @listed_screen_items
        when "metadata"
          raise DurableAssistants::Passbolt::Error if id != @screen_entry_id || @current_metadata.nil?
          include_vault_user ? @current_metadata.merge("vault_user_id" => @vault_user) : @current_metadata
        when "screen-read", "read"
          raise DurableAssistants::Passbolt::Error if id != @screen_entry_id
          @on_screen_read&.call
          values = answers.fetch("read").merge(@secret_metadata || @current_metadata || {})
          @rotated_password ? values.merge("password" => @rotated_password) : values
        end
      end
    end

    def screen_secret_reads = @vault_requests.count { |operation, _| operation.in?(%w[ screen-read read ]) }

    def screen_result
      { "signIn" => "Bank", "site" => SCREEN_SITE, "sites" => [ SCREEN_SITE, SCREEN_ALTERNATE ], "step" => "sign_in", "screenCheck" => "exact-origin-v1" }
    end

    def screen_password(account:)
      { "site" => SCREEN_SITE, "sites" => [ SCREEN_SITE, SCREEN_ALTERNATE ], "host" => "bank.example", "username" => "maya", "password" => PASSWORD, "account" => account }
    end

    def redeem(call_id: "toolu_1", screen_check: "exact-origin-v1")
      payload = invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments: { "name" => "Bank" }, call_id: call_id)
      payload.slice(:actorId, :workspaceId, :conversationId, :taskId, :callId).merge(screenCheck: screen_check).compact
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      previous = Rails.logger
      Rails.logger = ActiveSupport::BroadcastLogger.new(previous, logger)
      ActionController::Base.logger = Rails.logger
      yield
      output.string
    ensure
      Rails.logger = previous
      ActionController::Base.logger = previous
    end
end
