require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# After sign-up (/setup): the person's first agent and a check of their phone
# and email for its hello, whose email links Gmail's Google sign-in.
class AfterSignUpTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  test "/setup needs a sign-in" do
    get "/setup"

    assert_redirected_to sign_in_path
  end

  test "the agent's card, then to check the phone and email, with no Gmail or Calendar to connect" do
    sign_in_via_ajent
    get "/setup"

    assert_response :success
    assert_select "li#card_agent_#{starter.id}" do
      assert_select ".agent-card__name", starter.name
    end
    assert_select "h1", "Check your email."
    assert_select "p", "#{starter.name} just sent you an email. Reply to it and tell her what to take off your plate first."
    assert_select "p", "Nothing yet? Check your spam folder."
    assert_select "form[action=?]", connectors_path(workspace_id: starter.workspace_id), count: 0
  end

  test "still nothing: one fixed address for help, support@example.com, and no phone number" do
    sign_in_via_ajent
    get "/setup"

    assert_select "p", "Still nothing? Write to support@example.com." do
      assert_select "a[href=?]", "mailto:support@example.com", "support@example.com"
    end
    assert_no_match(/Still nothing\?[^<]*\d{3}/, response.body)
  end

  test "still nothing: the address is the install's support address" do
    sign_in_via_ajent
    with_setting(:app, :support_address, "help@office.example") { get "/setup" }

    assert_select "p", "Still nothing? Write to help@office.example." do
      assert_select "a[href=?]", "mailto:help@office.example"
    end
  end

  test "with no cell kept, it says she texts only US and Canadian cells and works by email until one is added" do
    sign_in_via_ajent
    assert_nil person.approval_phone
    get "/setup"

    assert_select "p", "She can text only US and Canadian cells. Until you add one, she works with you by email."
    assert_no_match(/start with \+1/, response.body)
  end

  test "Open on her card goes to her card on home, not her thread" do
    sign_in_via_ajent
    get "/setup"

    assert_select "li#card_agent_#{starter.id} a.agent-card__open[href=?]", root_path(anchor: "home_agent_#{starter.id}"), text: "Open"
    assert_select "a[href=?]", conversation_path(starter.conversation), count: 0
  end

  test "how to reach the agent: its number from their cell, or its address from the email they signed up with" do
    with_setting(:mail, :domain, "agents.example.com") do
      with_setting(:mail, :smtp_address, "smtp.example.com") do
        sign_in_via_ajent(email: "marco@example.com", name: "Marco Example")
        starter.update_columns(name: "Jane", email_name: "jane")
        get "/setup"
        assert_select "p", { text: /To reach/, count: 0 }, "not before Jane has a number"

        starter.update_column(:phone_number, "5550100162")
        get "/setup"
        assert_select "p", "To reach Jane, text (555) 010-0162 from your cell or email jane@agents.example.com from marco@example.com."
        assert_operator response.body.index("Reply to it and tell her"), :<, response.body.index("To reach Jane")
      end
    end
  end

  # Screens use curly quotes (’ “ ”); her texts, shown as they look on the phone, keep the straight ' a text sends.
  test "no straight quote in its words, but her texts as sent" do
    sign_in_via_ajent
    ApprovalPhone.create!(user: person, agent: starter, number: "6045550111", confirmed_at: Time.current, texts_agreed_at: Time.current)
    get "/setup"

    body = Nokogiri::HTML5(response.body).at("body")
    assert body.at_css(".setup__bubble"), "her texts are shown"
    body.css("script, style, template, .setup__bubble").each(&:remove)
    straight = body.xpath(".//text()").map(&:text).grep(/['"]/).map(&:squish)
    assert_empty straight, "straight ' or \" in /setup's words"
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    def starter = person.agents.sole
end
