require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# #5B: after the sign-up form (and code, or skipping the code), people go
# straight to /setup; /setup never loops waiting for a phone number and never
# waits for the computer; untrue words ("Sign the offer", "Step 2 of 2",
# "Step 1 of 3") are removed while all business fields, required cell, and
# legal/911/SMS notices remain intact.
class SignUp5bTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    stub_voipms
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "sign-up form keeps business fields, required cell, and exact legal notices, and drops untrue words" do
    card_on do
      sign_in_via_ajent(subject: "5b-form", email: "alex@example.com", name: "Alex Example")
      get edit_sign_up_path
      assert_response :success

      # Today's form fields and exact legal notices stay intact.
      assert_select "input[name='sign_up[agent_name]']"
      assert_select "input[name='sign_up[username]']"
      assert_select "input[name='sign_up[number]'][required]"
      assert_select "input[name='sign_up[business_name]']"
      assert_select "input[name='sign_up[business_kind]']"
      assert_select "input[name='sign_up[take_first][]']"
      assert_select "textarea[name='sign_up[day_one]']"
      assert_select "input[name='sign_up[texts]']"
      assert_select "input[name='sign_up[emergency_notice]'][required]"
      assert_select "input[name='sign_up[terms]'][required]"
      assert_includes response.body, "can’t call 911 or other emergency services."
      assert_includes response.body, "I choose the English version of the"

      # Untrue words removed.
      assert_no_match(/STEP 2 OF 2/i, response.body)
      assert_no_match(/Sign the offer/i, response.body)
      assert_select "input[type=submit][value='Continue']"
    end
  end

  test "after the form, people go straight to /setup and never loop on getting her phone number or wait for the computer" do
    card_on do
      with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
        with_setting(:pi_durable, :self_serve_boxd, true) do
          sign_in_via_ajent(subject: "5b-setup", email: "sam@example.com", name: "Sam Example")
          starter = signed_in.starter
          starter.workspace.update!(self_serve: true)
          starter.create_computer!(provider: "boxd", state: "on")
          assert starter.conversation.setting_up?, "computer is not ready yet"

          patch sign_up_path, params: { sign_up: { agent_name: "Jane", username: "sam", number: "6045550199", emergency_notice: "1", terms: "1" } }
          assert_redirected_to setup_path

          # Zero sidecar calls on /setup; no meta-refresh loop; no "Step 1 of 3"; Google and chat both available.
          get setup_path
          assert_response :success
          assert_select "meta[http-equiv='refresh']", count: 0
          assert_no_match(/Step \d+ of \d+/i, response.body)
          assert_select "a[href=?]", conversation_page_path(starter.reload.conversation)
          assert_select "button", text: "Connect Google"
          assert_includes response.body, "is getting her phone number"
        end
      end
    end
  end

  test "on the code screen, Skip for now goes to /setup (not Home) with no step count, and confirming the code also lands on /setup" do
    card_on do
      sign_in_via_ajent(subject: "5b-code", email: "pat@example.com", name: "Pat Example")
      starter = signed_in.starter
      starter.workspace.update!(self_serve: true)
      starter.update_columns(phone_number: "4165550100")

      patch sign_up_path, params: { sign_up: { agent_name: "Jane", username: "pat", number: "6045550199", emergency_notice: "1", terms: "1" } }
      assert_redirected_to setup_path

      get setup_path
      assert_response :success
      assert_no_match(/Step \d+ of \d+/i, response.body)
      assert_select "h1", "#{starter.reload.name} just texted you a code."
      assert_select "a[href=?]", setup_path(skip_code: 1), "Skip for now"

      get setup_path(skip_code: 1)
      assert_response :success
      assert_no_match(/Step \d+ of \d+/i, response.body)
      assert_select "button", text: "Connect Google"
      assert_select "a[href=?]", conversation_page_path(starter.reload.conversation)
    end
  end

  private
    def signed_in = User.order(:id).last # tenancy-ok: test reads the user it signed in

    def card_on(&block)
      with_setting(:app, :sign_up_card, true, &block)
    end
end
