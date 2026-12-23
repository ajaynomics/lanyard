require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# /setup is one page after signing up: confirm her cell if her number is ready
# (with Skip for now going straight into /setup unless headless), otherwise
# show her card, chat link, and optional Gmail connect on one page with no
# step count and no meta-refresh wait loop.
class SetupStepsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_voipms_settings
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    host! "localhost"
    sign_in_via_ajent
    starter.workspace.update!(self_serve: true)
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_voipms_settings
  end

  test "her cell not yet confirmed and no number yet: /setup shows the setup page with a note, never loops, and shows no step count" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code_sent_at: Time.current)
    get "/setup"

    assert_response :success
    assert_select "meta[http-equiv='refresh']", count: 0
    assert_select "p", { text: /\AStep \d/, count: 0 }
    assert_includes response.body, "#{starter.name} is getting her phone number."
    assert_select "button", text: "Connect Google"
  end

  # The screen's code is sent as it is, and nothing is typed after.
  test "her cell's code page says to send the screen's code as it is, with nothing to type" do
    starter.update_columns(phone_number: "4165550100")
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code: "482913", code_sent_at: Time.current, attempts: 0)
    get "/setup"

    assert_select "p small", "Send it as it is. Once it arrives, this screen moves on by itself and there’s nothing to type."
    assert_no_match(/different code from ours/, response.body)
  end

  # Headed, the code screen can be skipped for now (straight to /setup); headless, there is no skip.
  test "her cell's code page: headed, Skip for now goes to /setup; headless, set anywhere, there is no skip" do
    starter.update_columns(phone_number: "4165550100")
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code: "482913", code_sent_at: Time.current, attempts: 0)
    note = "Texts from #{starter.name} start once your cell is confirmed."

    get "/setup"
    assert_select "h1", "#{starter.name} just texted you a code."
    assert_select "a[href=?]", setup_path(skip_code: 1), "Skip for now"
    assert_select "p", note

    with_setting(:app, :delivery, "headless") { get "/setup" }
    assert_select "h1", "#{starter.name} just texted you a code."
    assert_select "a", text: "Skip for now", count: 0
    assert_no_match "start once your cell is confirmed", response.body

    starter.update_columns(delivery: "headless")
    get "/setup"
    assert_select "a", text: "Skip for now", count: 0
    assert_no_match "start once your cell is confirmed", response.body
  end

  test "her cell confirmed: one setup page shows her email, chat link, and Connect Google with no step count" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", confirmed_at: Time.current)
    get "/setup"

    assert_select "h1", /\ASay hello to /
    assert_select "p", { text: /\AStep \d/, count: 0 }
    assert_select "button", text: "Connect Google"
    assert_select "main a[href=?]", conversation_page_path(starter.conversation), count: 1, text: "Start chatting with #{starter.name}"
  end

  test "Connect Google on /setup goes to Google in one press: the bundle POST, not a page with a second button" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", confirmed_at: Time.current)
    get "/setup"

    assert_select "a", text: "Connect Google", count: 0
    form = css_select("form[method=post]").find { it.at_css("button")&.text == "Connect Google" }
    assert form, "Connect Google is a form's button"
    assert_equal google_bundle_sign_in_path(workspace_id: starter.workspace_id), form["action"]
    assert_equal "false", form["data-turbo"], "Google's page is another site: the browser goes there itself"

    post form["action"], params: { return_to: setup_path }
    assert_response :redirect
    assert_equal "accounts.google.com", URI(response.location).host

    with_setting(:app, :google_unverified, true) { get "/setup" }
    assert_select "#setup_google .ui-card__actions + p", /\ADuring early access, Google will warn .* Tap “Advanced”/, "the warning's way past is under the button"
  end

  test "no cell and nothing to connect: one setup page, no list, and its one way on opens her chat" do
    starter.workspace.update!(self_serve: false)
    get "/setup"

    assert_select "h1", /\ASay hello to /
    assert_select "p", { text: /\AStep \d/, count: 0 }
    assert_select "main a[href=?]", conversation_page_path(starter.conversation), count: 1, text: "Start chatting with #{starter.name}"
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    def starter = person.starter
end
