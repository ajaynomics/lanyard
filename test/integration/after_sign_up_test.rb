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

  test "her badge, then to say hello, with no Gmail or Calendar to connect" do
    sign_in_via_ajent
    get "/setup"

    assert_response :success
    assert_select ".offer__badge .offer__name", starter.name
    assert_select "h1", /\ASay hello to /
    assert_select "summary", "#{starter.name} just sent you an email. Not there?"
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

  test "its one way on opens her chat, never her card on home" do
    sign_in_via_ajent
    get "/setup"

    chat = conversation_page_path(starter.conversation)
    assert_select "main a[href=?]", chat, count: 1, text: "Start chatting with #{starter.name}"
    assert_select "a[href=?]", root_path(anchor: "home_agent_#{starter.id}"), count: 0
  end

  test "how to reach the agent is on her badge: her address, and her number once she has one" do
    with_setting(:mail, :domain, "agents.example.com") do
      with_setting(:mail, :smtp_address, "smtp.example.com") do
        sign_in_via_ajent(email: "marco@example.com", name: "Marco Example")
        starter.update_columns(name: "Jane", email_name: "jane")
        get "/setup"
        assert_equal [ "Jane", "jane@agents.example.com" ], css_select(".offer__badge div p").map { it.text.squish }.compact_blank
        assert_select ".offer__email", "Email her from marco@example.com, so she knows it’s you."

        starter.update_column(:phone_number, "5550100162")
        get "/setup"
        assert_equal [ "Jane", "(555) 010-0162", "jane@agents.example.com" ], css_select(".offer__badge div p").map { it.text.squish }
        assert_select ".offer__email", "Text her from your own cell or email her from marco@example.com, so she knows it’s you."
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
