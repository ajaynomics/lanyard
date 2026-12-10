require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Home, after sign-in and after sign-up, is the person's assistant as a card:
# her name, her number to text and her address to email. Her threads are a
# small link away, on their own page; the phone app's first tab is still that list.
class CardHomeTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  NATIVE = { "User-Agent" => "Hotwire Native iOS; Turbo Native iOS" }.freeze

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "home is her card: her name, Text her and Email her, and no message box or thread list" do
    with_mail_and_google do
      sign_in_via_ajent(email: "marco@example.com", name: "Marco Example")
      starter.update!(name: "Robin", phone_number: "6045550123")

      get root_path

      assert_response :success
      assert_select "##{dom_id(starter, :home)}" do
        assert_select "h2", "Robin"
        assert_select "a[href=?]", "sms:+16045550123", text: "Text her"
        assert_select "a[href=?]", "mailto:#{starter.email_address}", text: "Email her"
        assert_select "a[href=?]", conversations_path(agent_id: starter.id), text: "Conversations"
      end
      assert_select "form#composer", count: 0
      assert_select "textarea", count: 0
      assert_select "#conversations, .agent-lenses, .agent-directory__cards", count: 0
    end
  end

  test "with no number or address yet, the card says so instead of a link" do
    sign_in_via_ajent
    get root_path

    assert_select "##{dom_id(starter, :home)}" do
      assert_select "a[href^='sms:'], a[href^='mailto:']", count: 0
      assert_select "p", "No number yet"
      assert_select "p", "No email yet"
    end
  end

  test "after sign-up's setup page, home is her card too" do
    sign_in_via_ajent
    get "/setup"
    assert_response :success

    get root_path
    assert_select "##{dom_id(starter, :home)} h2", starter.name
  end

  test "Jane has her drawing; one renamed keeps her initial" do
    sign_in_via_ajent
    starter.update!(name: "Jane")
    get root_path
    assert_select "##{dom_id(starter, :home)} img[src='/brand/jane-avatar.svg'][alt=''][width][height]"

    starter.update!(name: "Robin")
    get root_path
    assert_select "##{dom_id(starter, :home)} img", count: 0
    assert_select "##{dom_id(starter, :home)} .ui-avatar[data-initials=R]"
  end

  test "more than one assistant: a card each, stacked" do
    sign_in_via_ajent
    second = person.start_agent("Robin", workspace: starter.workspace)

    get root_path

    assert_select "[id^='home_agent_']", count: 2
    assert_select "##{dom_id(second, :home)} h2", "Robin"
  end

  test "her card says how many of hers wait for your OK and links to Needs you; with none, no line" do
    sign_in_via_ajent
    other = person.start_agent("Robin", workspace: starter.workspace)

    get root_path
    assert_select ".home-card__waiting", count: 0

    waiting(starter, "Tea?")
    get root_path
    assert_select "##{dom_id(starter, :home)} a.home-card__waiting[href=?]", approvals_path, text: "1 waiting for your OK"
    assert_select "##{dom_id(other, :home)} .home-card__waiting", count: 0

    waiting(starter, "Coffee?")
    get root_path
    assert_select "##{dom_id(starter, :home)} a.home-card__waiting[href=?]", approvals_path, text: "2 waiting for your OK"

    starter.conversation.invocations.update_all(state: "denied")
    get root_path
    assert_select ".home-card__waiting", count: 0
  end

  test "a self-serve owner's card says it in the approved words: 1 thing, or N things, waiting for your yes" do
    sign_in_via_ajent
    starter.workspace.update!(self_serve: true)

    waiting(starter, "Tea?")
    get root_path
    assert_select "##{dom_id(starter, :home)} a.home-card__waiting[href=?]", approvals_path, text: "1 thing waiting for your yes"

    waiting(starter, "Coffee?")
    get root_path
    assert_select "##{dom_id(starter, :home)} a.home-card__waiting[href=?]", approvals_path, text: "2 things waiting for your yes"
    assert_select "##{dom_id(starter, :home)}", text: /waiting for your OK/, count: 0
  end

  test "her threads stay on their own page, the list with its lenses" do
    sign_in_via_ajent
    get conversations_path(lens: "list")

    assert_response :success
    assert_select "#conversations"
    assert_select ".agent-lenses"
  end

  test "the phone app's first tab is still the list" do
    sign_in_via_ajent
    get root_path, headers: NATIVE

    assert_response :success
    assert_select "h1", "Agents"
    assert_select "#conversations"
    assert_select "[id^='home_agent_']", count: 0
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    def starter = person.starter

    def waiting(agent, question)
      conversation = agent.conversation || create_conversation(agent)
      conversation.invocations.create!(task_id: "7", call_id: "toolu_#{question.hash.abs}", tool_name: "ask_person",
        arguments: { "question" => question }, digest: question, state: "awaiting_person", expires_at: 1.day.from_now)
    end

    def with_mail_and_google(&block)
      with_setting(:mail, :domain, "agents.example.com") do
        with_setting(:mail, :smtp_address, "smtp.example.com") do
          with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }, &block)
        end
      end
    end
end
