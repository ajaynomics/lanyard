require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The sign-up card (SignUp) holds its terms, the emergency notice and the cell check: until it is signed, someone
# signed in is sent back to it from every page of the app, however they got there, not only on the way in. Signing
# out, the card itself and the public pages still load. The username form stays offered once, on the way in.
class SignUpCardHeldTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "signed in through the provider but not signed the card: every page of the app sends her back to it" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example")
      assert_equal edit_sign_up_path, path

      [ root_path, conversations_path, settings_path, settings_account_path, agent_page_path(signed_in.starter),
        conversation_path(signed_in.starter.conversation || create_conversation(signed_in.starter)) ].each do |page|
        get page
        assert_redirected_to edit_sign_up_path, page
      end
    end
  end

  test "not signed the card: a message to her agent, sent as a Turbo Stream or JSON as the composer does, is refused" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example")
      conversation = signed_in.starter.conversation || create_conversation(signed_in.starter)
      submitted = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/.*/submissions}).to_return(status: 202, body: { id: 1, status: "queued" }.to_json)

      post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "held-1" }, as: :turbo_stream
      assert_response :forbidden, "a Turbo Stream message is refused, not sent on"
      post conversation_submissions_path(conversation), params: { content: "Hello", request_id: "held-2" }, as: :json
      assert_response :forbidden, "a JSON message is refused too"

      assert_not_requested submitted
      assert_empty conversation.submissions.reload
    end
  end

  test "not signed the card: the card, signing out and the public pages still load" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example")

      with_setting(:app, :legal_pages, true) do
        with_setting(:app, :marketing_pages, true) do
          [ edit_sign_up_path ].each do |page|
            get page
            assert_response :success, page
          end
        end
      end
      delete sign_out_path
      assert_response :redirect
      assert_not_equal edit_sign_up_path, URI(response.location).path
    end
  end

  test "once the card is signed, the app's pages load" do
    card_on do
      sign_in_via_ajent(subject: "77", email: "marco@example.com", name: "Marco Example")
      patch sign_up_path, params: { sign_up: { number: "6045550199", address: "12 Main Street", emergency_notice: "1", terms: "1" } }
      assert_redirected_to root_path

      [ root_path, conversations_path, settings_path ].each do |page|
        get page
        assert_response :success, page
      end
    end
  end

  test "someone who signed up before the card, with a username, is never sent to it" do
    sign_in_via_ajent email: "operator@example.com"
    patch username_path, params: { user: { username: "maya-k" } }

    card_on do
      [ root_path, conversations_path, settings_path ].each do |page|
        get page
        assert_response :success, page
      end
    end
  end

  test "the username form stays offered once, on the way in: another page goes on without it" do
    sign_in_via_ajent email: "operator@example.com"
    assert_equal edit_username_path, path

    get settings_path
    assert_response :success
  end

  private
    def signed_in = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") { with_setting(:voipms, :order_pop, "16", &block) }
          end
        end
      end
    end
end
