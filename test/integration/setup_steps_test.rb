require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# On one long page a new person ended up scrolling below the setup, so it is steps.
# /setup is one step to a page: her cell, meeting her agent, then Google (optional, skippable), then home.
# Each page says which step it is and shows the steps left as a short list.
class SetupStepsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    host! "localhost"
    sign_in_via_ajent
    starter.workspace.update!(self_serve: true)
  end

  teardown { Rails.application.config.x.connectors[:apps] = @apps }

  test "her cell not yet confirmed: the wait for her code is step 1 of 3" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code_sent_at: Time.current)
    get "/setup"

    assert_select "h1", "#{starter.name} is getting her phone number."
    assert_select "p", "Step 1 of 3"
    assert_steps [ "Confirm your cell", "current" ], [ "Meet #{starter.name}", nil ], [ "Connect Gmail (optional)", nil ]
  end

  # The screen's code is sent as it is, and nothing is typed after.
  test "her cell's code page says to send the screen's code as it is, with nothing to type" do
    starter.update_columns(phone_number: "4165550100")
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code: "482913", code_sent_at: Time.current, attempts: 0)
    get "/setup"

    assert_select "p small", "Send it as it is. Once it arrives, this screen moves on by itself and there’s nothing to type."
    assert_no_match(/different code from ours/, response.body)
  end

  # Headed, the code screen can be skipped for now; headless, whose words go to her cell, it can't.
  test "her cell's code page: headed, Skip for now goes to her agent's card; headless, set anywhere, there is no skip" do
    starter.update_columns(phone_number: "4165550100")
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code: "482913", code_sent_at: Time.current, attempts: 0)
    note = "Texts from #{starter.name} start once your cell is confirmed."

    get "/setup"
    assert_select "h1", "#{starter.name} just texted you a code."
    assert_select "a[href=?]", root_path(anchor: "home_agent_#{starter.id}"), "Skip for now"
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

  test "her cell confirmed: meeting her is step 2 of 3, and Gmail waits for its own page" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", confirmed_at: Time.current)
    get "/setup"

    assert_select "h1", "Check your email."
    assert_select "p", "Step 2 of 3"
    assert_steps [ "Confirm your cell", "done" ], [ "Meet #{starter.name}", "current" ], [ "Connect Gmail (optional)", nil ]
    assert_select "a", text: "Connect Gmail", count: 0
    assert_select "a[href=?]", setup_path(step: "connect"), "Next"

    get setup_path(step: "connect")
    assert_select "h1", "Connect your Gmail."
    assert_select "p", "Step 3 of 3"
    assert_steps [ "Confirm your cell", "done" ], [ "Meet #{starter.name}", "done" ], [ "Connect Gmail (optional)", "current" ]
    assert_select "a[href=?]", root_path(anchor: "home_agent_#{starter.id}"), "Skip for now"
  end

  # Connect Gmail opened a page with a second Connect Gmail. Here she is signed in
  # on the app's own page, so its button is her link's own same-origin POST, and one press reaches Google.
  test "Connect Gmail on its step goes to Google in one press: the link's own POST, not a page with a second button" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", confirmed_at: Time.current)
    get setup_path(step: "connect")

    assert_select "a", text: "Connect Gmail", count: 0
    form = css_select("form[method=post]").find { it.at_css("button")&.text == "Connect Gmail" }
    assert form, "Connect Gmail is a form's button"
    assert_match %r{\A/connect/google/[^/]+\z}, URI(form["action"]).path
    assert_equal "false", form["data-turbo"], "Google's page is another site: the browser goes there itself"

    post URI(form["action"]).path, headers: { "Sec-Fetch-Site" => "same-origin" }
    assert_response :see_other
    assert_equal "accounts.google.com", URI(response.location).host
    assert_equal starter, GoogleAccountStart.sole.mcp_server.conversation.agent

    with_setting(:app, :google_unverified, true) { get setup_path(step: "connect") }
    assert_select "form[method=post] + p", /\ADuring early access, Google will warn .* Tap “Advanced”/, "the warning's way past is under the button"
  end

  test "no cell and nothing to connect: meeting her is the only step, no list, and Done goes home" do
    starter.workspace.update!(self_serve: false)
    get "/setup"

    assert_select "h1", "Check your email."
    assert_select ".setup__steps", count: 0
    assert_select "p", { text: /\AStep \d/, count: 0 }
    assert_select "a[href=?]", root_path(anchor: "home_agent_#{starter.id}"), "Done"

    get setup_path(step: "connect")
    assert_select "h1", "Check your email."
    assert_select "a", text: "Connect Gmail", count: 0
  end

  test "an unknown step, or connect before her cell is confirmed, shows the step she is on" do
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", code_sent_at: Time.current)
    get setup_path(step: "connect")
    assert_select "h1", "#{starter.name} is getting her phone number."

    person.approval_phone.update!(confirmed_at: Time.current)
    get setup_path(step: "elsewhere")
    assert_select "h1", "Check your email."
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    def starter = person.agents.sole

    # Each step's words and state, in order: "done", "current" (aria-current="step"), or nil for one to come.
    def assert_steps(*expected)
      items = css_select(".setup__steps li")
      assert_equal expected.size, items.size, "one item per step"
      assert_equal expected, items.map { [ it.text.squish, it["aria-current"] == "step" ? "current" : it["data-done"] && "done" ] }
      assert_empty items.select { it["aria-current"] && it["data-done"] }.map(&:text), "the step she is on is not yet done"
    end
end
