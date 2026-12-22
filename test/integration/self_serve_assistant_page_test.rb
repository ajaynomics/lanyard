require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A self-serve owner's page for her assistant, in
# her words. No model or thinking, no Advanced, her own time zone, and Delete
# names her. An ordinary owner's page is as it was.
class SelfServeAssistantPageTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.update!(name: "Rosa")
    @workspace = @agent.workspace
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  # Her address comes from the install's mail settings (Agent#email_address, Workspace#agents_mail?), which sign-up
  # never checks (User, self-serve workspace). A rename changes her name alone (AgentsController#update), so in
  # the approved words it keeps her conversations.
  test "a self-serve assistant without an address keeps her conversations on a new name" do
    remove_email_settings
    @workspace.update!(self_serve: true)
    assert_nil @agent.reload.email_address
    get agent_path(@agent)

    assert_response :success
    assert_select "#agent_identity .ui-group__help", text: "A new name keeps her conversations."
    assert_no_match(/threads/i, response.body.gsub(/<[^>]*>/, " "))
  end

  # Agents::MailAccountsController takes a self-serve owner's own mail account, her only address too (primary),
  # wherever the install has a vault for her. In the approved words, a new name keeps her conversations there too.
  test "a self-serve assistant whose own mail account is her only address keeps her conversations on a new name" do
    @workspace.update!(self_serve: true)
    @agent.create_mail_account!(address: "desk@mail.example.com", smtp_host: "smtp.mail.example.com", vault_entry: "Agent mailbox", primary: true)
    assert @agent.reload.mail_primary?
    get agent_path(@agent)

    assert_response :success
    assert_select "#agent_identity .ui-group__help", text: "A new name keeps her conversations."
    assert_no_match(/threads/i, response.body.gsub(/<[^>]*>/, " "))
  end

  test "a self-serve owner's assistant page says it in the approved words, with her name and address" do
    @workspace.update!(self_serve: true)
    @agent.user.update!(username: "owner")
    get agent_page_path(@agent) # with a username, its settings live under it (AgentsController#show)

    assert_select "#agent_identity .ui-group__help", text: "A new name keeps her conversations and her address."
    assert_select "#agent_pause .ui-group__help", text: "Pause stops her after the step she’s on. What people send her waits until you resume her."
    assert_select "#agent_notifications > .ui-group__help", text: "Her replies always arrive without a sound. Off stops her “Needs you” emails."
    assert_select "#agent_title_help", text: "Her job title, shown beside her name. She uses it from her next message."
    assert_select "label[for=agent_time_zone]", text: "Her time zone"
    assert_select "#agent_time_zone_help", text: "She keeps your hours in this time zone."
    assert_select "#delete_agent_title", text: "Delete Rosa"
    assert_select "#delete_agent_help", text: "Deleting Rosa deletes her conversations, notes, routines and documents, and everything on her computer. " \
      "Her address, #{@agent.email_address}, stops working. This can’t be undone."
    assert_select "#delete_agent label", text: "Type Rosa to confirm"
    assert_select "#delete_agent input[type=submit][value=?]", "Delete Rosa"
  end

  test "a self-serve owner's assistant page has no model, thinking or Advanced" do
    @workspace.update!(self_serve: true)
    get agent_path(@agent)

    assert_select "select[name='agent[model]']", count: 0
    assert_select "select[name='agent[thinking_level]']", count: 0
    assert_select "select[name='agent[claude_route]']", count: 0
    assert_select "#agent_claude_route_help", count: 0
    assert_select "details.settings__advanced", count: 0
    assert_no_match(/Thinking|Model route|Advanced/, response.body)
    assert_select "select[name='agent[time_zone]']"
  end

  test "a self-serve owner can't change the model or thinking by hand, but her title and time zone still save" do
    @workspace.update!(self_serve: true)
    model, level = @agent.model, @agent.thinking_level

    patch agent_path(@agent), params: { agent: { model: "made-up/other-model" } }
    assert_response :not_found
    patch agent_path(@agent), params: { agent: { thinking_level: "high" } }
    assert_response :not_found
    assert_equal [ model, level ], @agent.reload.values_at(:model, :thinking_level)

    patch agent_path(@agent), params: { agent: { title: "Office Manager", time_zone: "Pacific Time (US & Canada)" } }
    assert_equal [ "Office Manager", "Pacific Time (US & Canada)" ], @agent.reload.values_at(:title, :time_zone)
  end

  test "her time zone lists Canada's zones in words first, then the rest under Other time zones" do
    @workspace.update!(self_serve: true)
    canada = [ "Pacific time", "Mountain time", "Saskatchewan time", "Central time", "Eastern time", "Atlantic time", "Newfoundland time" ]

    get agent_path(@agent)
    assert_equal canada, css_select("select[name='agent[time_zone]'] > option").map(&:text)
    others = css_select("select[name='agent[time_zone]'] > optgroup[label='Other time zones…'] > option")
    assert_equal ActiveSupport::TimeZone.all.size - canada.size, others.size
    assert_includes others.map(&:text), "(GMT+00:00) London"

    patch agent_path(@agent), params: { agent: { time_zone: "Eastern Time (US & Canada)" } }
    assert_equal "Eastern Time (US & Canada)", @agent.reload.time_zone
    get agent_path(@agent)
    assert_select "select[name='agent[time_zone]'] option[selected]", count: 1, text: "Eastern time"
  end

  test "an ordinary owner's page keeps its old lines, model and thinking, Delete agent and Advanced" do
    get agent_path(@agent)

    assert_select "#agent_identity .ui-group__help", text: /A new name keeps its threads and its address\. Only its workspace’s owner changes the address/
    assert_select "#agent_title_help", text: /beside its name in your list of agents/
    assert_select "#agent_pause .ui-group__help", text: /\APausing stops Rosa at its next step/
    assert_select "#agent_notifications > .ui-group__help", text: /\AReplies and errors always arrive quietly\./
    assert_select "#delete_agent_help", text: /\ADeleting Rosa deletes its thread, notes, routines and documents\./
    assert_select "label[for=agent_time_zone]", text: "Time zone"
    assert_select "#agent_time_zone_help", count: 0
    assert_select "select[name='agent[model]']"
    assert_select "select[name='agent[thinking_level]']"
    assert_select "#agent_claude_route_help", text: /Thinking is how much the model thinks/
    assert_select "#delete_agent_title", text: "Delete agent"
    assert_select "#delete_agent input[type=submit][value=?]", "Delete Rosa"
    assert_select "details.settings__advanced summary", text: "Advanced"
  end

  # The approved words for Off on an agent's own page (after #1580): its requests go to others who can
  # answer them, or stay in Needs you; not "cards still appear in the app".
  test "an ordinary owner's page says what Off does now, in either look" do
    { false => "Off also stops this assistant’s notifications and Needs you emails to you. Its requests for your yes go to others who can answer them, or stay in Needs you if no one else can.",
      true => "Off also stops her notifications and Needs you emails to you. Her requests for your yes go to others who can answer them, or stay in Needs you if no one else can." }.each do |paperwork, off|
      with_setting(:app, :paperwork_look, paperwork) { get agent_path(@agent) }
      assert_select "#agent_notifications > .ui-group__help", { text: /\AReplies and errors always arrive quietly\. Use default follows your Notifications settings\. #{Regexp.escape(off)}\z/ }, "paperwork look: #{paperwork}"
      assert_no_match(/cards still appear in the app/, response.body)
    end
  end
end
