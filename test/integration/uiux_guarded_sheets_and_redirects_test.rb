require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

class UiuxGuardedSheetsAndRedirectsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper

  APP = { "User-Agent" => "NativeSignIn/1; APNs/sandbox; Hotwire Native iOS; Turbo Native iOS; bridge-components: [alert button form haptic menu share toast approval tab-badge]" }.freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in person
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "answering a question from Needs you sheet closes the sheet on Hotwire Native and returns to conversation on web" do
    question = create_question("q1")

    post conversation_invocation_answer_path(@conversation, question),
      params: { from: "approvals", answer: { text: "Friday" } }, headers: APP
    assert_redirected_to turbo_refresh_historical_location_url

    web_question = create_question("q1-web")
    post conversation_invocation_answer_path(@conversation, web_question),
      params: { from: "approvals", answer: { text: "Saturday" } }
    assert_redirected_to conversation_page_path(@conversation)
    assert_response :see_other
  end

  test "invalid answer from Needs you sheet redirects back to approval_path with alert, and to conversation without from" do
    question = create_question("q-invalid")

    post conversation_invocation_answer_path(@conversation, question),
      params: { from: "approvals", answer: { text: "" } }
    assert_redirected_to approval_path(question)
    assert_response :see_other
    assert flash[:alert].present?

    post conversation_invocation_answer_path(@conversation, question),
      params: { answer: { text: "" } }
    assert_redirected_to conversation_page_path(@conversation)
    assert_response :see_other
    assert flash[:alert].present?
  end

  test "expired invocation conflict from Needs you sheet refreshes historical location on native and goes to approvals on web" do
    expired = @conversation.invocations.create!(task_id: "2", call_id: "q2", tool_name: "ask_person",
      arguments: { "question" => "Which day?" }, digest: "d2", state: "awaiting_person", expires_at: 1.minute.ago)

    post conversation_invocation_answer_path(@conversation, expired),
      params: { from: "approvals", answer: { text: "Friday" } }, headers: APP
    assert_redirected_to turbo_refresh_historical_location_url
    assert_match(/already been answered or has expired/, flash[:alert])

    post conversation_invocation_answer_path(@conversation, expired),
      params: { from: "approvals", answer: { text: "Friday" } }
    assert_redirected_to approvals_path
    assert_response :see_other
    assert_match(/already been answered or has expired/, flash[:alert])
  end

  test "Needs you payment sheet renders Cancel with from=approvals, closes on native cancel, and handles Link error on approval_path" do
    with_link_wallet do
      invocation = create_payment_invocation("pay-1", link_id: "lsrq_1")

      get approval_path(invocation)
      assert_response :success
      assert_select "form[action=?] input[name='from'][value='approvals']",
        conversation_invocation_payment_path(@conversation, invocation)

      stub_request(:post, "#{DurableAssistants::Link::API}/spend_requests/lsrq_1/cancel")
        .to_return(status: 200, body: { id: "lsrq_1", status: "canceled" }.to_json, headers: { "Content-Type" => "application/json" })

      delete conversation_invocation_payment_path(@conversation, invocation),
        params: { from: "approvals" }, headers: APP
      assert_redirected_to turbo_refresh_historical_location_url
      assert_equal "canceled", invocation.payment_request.reload.state

      web_invocation = create_payment_invocation("pay-web", link_id: "lsrq_web")
      stub_request(:post, "#{DurableAssistants::Link::API}/spend_requests/lsrq_web/cancel")
        .to_return(status: 200, body: { id: "lsrq_web", status: "canceled" }.to_json, headers: { "Content-Type" => "application/json" })

      delete conversation_invocation_payment_path(@conversation, web_invocation), params: { from: "approvals" }
      assert_redirected_to conversation_page_path(@conversation)
      assert_response :see_other

      failing = create_payment_invocation("pay-err", link_id: "lsrq_err")
      stub_request(:post, "#{DurableAssistants::Link::API}/spend_requests/lsrq_err/cancel")
        .to_return(status: 500, body: { error: { message: "Link down" } }.to_json, headers: { "Content-Type" => "application/json" })

      delete conversation_invocation_payment_path(@conversation, failing), params: { from: "approvals" }
      assert_redirected_to approval_path(failing)
      assert_response :see_other
      assert_match(/Couldn’t cancel it at Link/, flash[:alert])

      delete conversation_invocation_payment_path(@conversation, failing)
      assert_redirected_to conversation_page_path(@conversation)
      assert_response :see_other
      assert_match(/Couldn’t cancel it at Link/, flash[:alert])
    end
  end

  test "stale approval from Needs you sheet redirects back to approval_path" do
    card = @conversation.invocations.create!(task_id: "3", call_id: "a1", tool_name: "change_yourself",
      arguments: { "instructions" => "Change" }, digest: "d3", state: "awaiting_person", expires_at: 1.day.from_now)

    post conversation_invocation_approval_path(@conversation, card),
      params: { from: "approvals", decision: "approve", version: "stale-version" }
    assert_redirected_to approval_path(card)
    assert_response :see_other
  end

  test "not_the_approver falls back to canonical conversation_page_path with see_other" do
    card = Approval::ToolEnable.open!(workspace: @agent.workspace, agent_id: @agent.id, owner: @user, request_id: SecureRandom.uuid)
    @user.update!(email: "other-owner@example.com")

    post conversation_invocation_approval_path(@conversation, card),
      params: { decision: "approve" }
    assert_redirected_to conversation_page_path(@conversation)
    assert_response :see_other
    assert flash[:alert].present?
  end

  test "SignUpsController#update refreshes historical location on Hotwire Native and redirects to root on web" do
    install_voipms_settings
    stub_voipms
    with_setting(:app, :sign_up_card, true) do
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 5) do
          with_setting(:voipms, :order_routing, "account:100001_agents") do
            with_setting(:voipms, :order_pop, "16") do
              sign_in_via_ajent(subject: "native-su", email: "native.su@example.com", name: "Native User")
              patch sign_up_path, params: sign_up_params("native.su@example.com"), headers: APP
              assert_redirected_to turbo_refresh_historical_location_url
              assert_equal "Signed. Check your email for what comes next.", flash[:notice]

              sign_in_via_ajent(subject: "web-su", email: "web.su@example.com", name: "Web User")
              patch sign_up_path, params: sign_up_params("web.su@example.com")
              assert_redirected_to root_path
              assert_response :see_other
              assert_equal "Signed. Check your email for what comes next.", flash[:notice]
            end
          end
        end
      end
    end
  ensure
    remove_voipms_settings
  end

  test "SkillAdding#added_skill returns see_other for both ready and needs-review skills" do
    @agent.workspace.update!(self_serve: false)

    post agent_skills_path(@agent),
      params: { skill: { name: "brief-notes", description: "Write briefly.", body: "Keep it short." } }
    assert_redirected_to agent_section_path(@agent, :skills)
    assert_response :see_other

    skill_md = Rack::Test::UploadedFile.new(StringIO.new("---\nname: review-skill\ndescription: Has a script.\n---\nRun the helper.\n"), "text/markdown", false, original_filename: "SKILL.md")
    helper_sh = Rack::Test::UploadedFile.new(StringIO.new("#!/bin/sh\necho hi\n"), "text/plain", false, original_filename: "run.sh")
    post agent_skills_path(@agent),
      params: { skill: { files: [ skill_md, helper_sh ], paths: [ "review-skill/SKILL.md", "review-skill/scripts/run.sh" ] } }
    skill = @agent.skills.find_by!(name: "review-skill")
    assert skill.needs_review?
    assert_redirected_to agent_skill_path(@agent, skill)
    assert_response :see_other
  end

  test "ApplicationController#agent_unavailable redirects with see_other on HTML" do
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(status: 503, body: { error: "down" }.to_json)

    post conversation_cancellations_path(@conversation), params: { request_id: SecureRandom.uuid }
    assert_redirected_to root_path
    assert_response :see_other
    assert flash[:alert].present?
  end

  private
    def create_question(call_id)
      @conversation.invocations.create!(task_id: "1", call_id: call_id, tool_name: "ask_person",
        arguments: { "question" => "Which day?" }, digest: "d-#{call_id}", state: "awaiting_person", expires_at: 1.day.from_now)
    end

    def create_payment_invocation(call_id, link_id:)
      arguments = { "amount" => 2450, "currency" => "usd", "payee" => "Corner Books",
        "checkout_url" => "https://shop.example.com/checkout", "reason" => "Two paperbacks." }
      invocation = @conversation.invocations.create!(task_id: "pay", call_id: call_id, tool_name: "pay_by_card",
        arguments: arguments, digest: "d-#{call_id}", state: "awaiting_person", expires_at: 1.day.from_now)
      invocation.payment_request.update!(state: :waiting, link_id: link_id,
        approval_url: "https://app.link.com/approve/#{link_id}", expires_at: 20.minutes.from_now)
      invocation
    end

    def with_link_wallet
      previous = Rails.application.config.x.link
      Rails.application.config.x.link = { client_id: "lwlpk_example", client_name: "Lanyard", test_mode: true }
      @agent.update!(tool_names: @agent.tool_names + [ "pay_by_card" ])
      @agent.create_computer!(provider: "sprites", state: "on") unless @agent.computer
      @user.update!(link_session: { "access_token" => "access-1", "refresh_token" => "refresh-1",
        "expires_at" => 2.days.from_now.to_i, "connected_at" => Time.current.to_i })
      yield
    ensure
      Rails.application.config.x.link = previous
    end

    def sign_up_params(email)
      { sign_up: { name: "Test Person", email: email, number: "6045550199", emergency_notice: "1", terms: "1" } }
    end
end
