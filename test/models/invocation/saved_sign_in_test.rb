require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

class Invocation::SavedSignInTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PassboltTestHelper

  ENTRY_ID = "22222222-2222-4222-8222-222222222222"
  VAULT_USER = "11111111-1111-4111-8111-111111111111"
  SIGN_IN_NAME = "Private Vault Bank"
  SIGN_IN_URL = "https://vault-bank.example/login"
  SECRET_ORIGIN = "https://vault-bank.example"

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

  test "all five vault error rescues in Invocation::SavedSignIn report to Rails.error with IDs only and never leak vault data" do
    # 1. prepare rescue VAULT::Error
    install_vault(fail_list: "vault down #{SIGN_IN_NAME} #{ENTRY_ID} #{PASSWORD}")
    prep_inv = create_invocation("call-prepare")
    prep_reports = capture_errors { prep_inv.saved_sign_in.reply({}) }
    assert_equal "failed", prep_inv.reload.state
    assert_single_safe_report(prep_reports, DurableAssistants::Passbolt::Error, prep_inv)

    # 2. verify rescue VAULT::Error
    install_vault
    verify_inv = create_invocation("call-verify")
    first = verify_inv.saved_sign_in.reply({})
    assert_equal "screenSignIn", first[:status]

    install_vault(fail_metadata: "metadata failed #{ENTRY_ID} #{VAULT_USER} #{SIGN_IN_URL}")
    verify_reports = capture_errors do
      verify_inv.saved_sign_in.reply({
        "screenProof" => first[:challenge],
        "screenTarget" => exact_target,
        "screenCheck" => Tool::SignInWithSavedPassword::SCREEN_CHECK
      })
    end
    assert_equal "failed", verify_inv.reload.state
    assert_single_safe_report(verify_reports, DurableAssistants::Passbolt::Error, verify_inv)

    # 3. grant! rescue VAULT::Error
    install_vault
    grant_inv = create_invocation("call-grant")
    start_grant = grant_inv.saved_sign_in.reply({})
    grant_inv.saved_sign_in.reply({
      "screenProof" => start_grant[:challenge],
      "screenTarget" => exact_target,
      "screenCheck" => Tool::SignInWithSavedPassword::SCREEN_CHECK
    })
    install_vault(fail_metadata: "grant check failed #{ENTRY_ID} #{VAULT_USER} #{PASSWORD}")
    grant_reports = capture_errors do
      assert_raises(Invocation::StaleApproval) do
        grant_inv.saved_sign_in.grant!(by: @alice, verified_email: @alice.email)
      end
    end
    assert_single_safe_report(grant_reports, DurableAssistants::Passbolt::Error, grant_inv)

    # 4. redeem rescue VAULT::MissingVaultUser
    install_vault
    redeem_inv = create_invocation("call-redeem")
    start_redeem = redeem_inv.saved_sign_in.reply({})
    assert start_redeem[:challenge]
    redeem_inv.saved_sign_in.reply({
      "screenProof" => start_redeem[:challenge],
      "screenTarget" => exact_target,
      "screenCheck" => Tool::SignInWithSavedPassword::SCREEN_CHECK
    })
    redeem_inv.approve!(by: @alice)
    cleared = redeem_inv.reload.saved_sign_in.reply({})
    assert_equal "done", cleared[:status]
    assert_equal "succeeded", redeem_inv.reload.state

    # Prepare usable_inv before removing workspace vault user
    install_vault
    usable_inv = create_invocation("call-usable")
    start_usable = usable_inv.saved_sign_in.reply({})
    usable_inv.saved_sign_in.reply({
      "screenProof" => start_usable[:challenge],
      "screenTarget" => exact_target,
      "screenCheck" => Tool::SignInWithSavedPassword::SCREEN_CHECK
    })

    install_vault(missing_user_on_read: true)
    redeem_reports = capture_errors do
      secret = redeem_inv.reload.saved_sign_in.redeem(
        screen_check: Tool::SignInWithSavedPassword::SCREEN_CHECK,
        proof: start_redeem[:challenge],
        target: exact_target
      )
      assert_nil secret
    end
    assert_single_safe_report(redeem_reports, DurableAssistants::Passbolt::MissingVaultUser, redeem_inv)

    # 5. usable? rescue VAULT::MissingVaultUser (via finish_approved)
    usable_inv.reload
    usable_inv.tool_class # memoize @toolset before passbolt_url changes concurrently
    @agent.workspace.update_column(:passbolt_url, "https://workspace-vault.example")
    usable_inv.agent.workspace.reload
    usable_reports = capture_errors do
      usable_inv.saved_sign_in.finish_approved
    end
    assert_equal "failed", usable_inv.reload.state
    assert_single_safe_report(usable_reports, DurableAssistants::Passbolt::MissingVaultUser, usable_inv)
  end

  private
    def create_invocation(call_id)
      payload = invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments: { "name" => SIGN_IN_NAME }, call_id: call_id)
      Invocation.create!(conversation: @conversation, task_id: payload[:taskId], call_id: call_id,
        tool_name: "sign_in_with_saved_password", arguments: { "name" => SIGN_IN_NAME },
        digest: payload[:digest], state: "pending", expires_at: 10.minutes.from_now,
        saved_sign_in_check: { "challenge" => "proof-challenge-#{call_id}" })
    end

    def exact_target = { "origin" => SECRET_ORIGIN, "tab" => "tab", "root" => "root/loader", "frames" => [ "root/loader" ] }

    def install_vault(fail_list: nil, fail_metadata: nil, missing_user_on_read: false)
      Rails.application.config.x.passbolt[:url] = "https://passwords.example"
      metadata = { "id" => ENTRY_ID, "name" => SIGN_IN_NAME, "uri" => SIGN_IN_URL, "uris" => [ SIGN_IN_URL ] }
      install_fake_native_vault do |operation, _id, answers, include_vault_user: false, **|
        case operation
        when "list"
          raise DurableAssistants::Passbolt::Error, fail_list if fail_list
          [ include_vault_user ? metadata.merge("vault_user_id" => VAULT_USER) : metadata ]
        when "metadata"
          raise DurableAssistants::Passbolt::Error, fail_metadata if fail_metadata
          include_vault_user ? metadata.merge("vault_user_id" => VAULT_USER) : metadata
        when "screen-read", "read"
          raise DurableAssistants::Passbolt::MissingVaultUser, "missing user #{VAULT_USER} #{SIGN_IN_URL}" if missing_user_on_read
          answers.fetch("read").merge(metadata)
        end
      end
    end

    def assert_single_safe_report(reports, error_class, invocation)
      matches = reports.select { it[:error].is_a?(RuntimeError) && it[:error].message.include?(error_class.name) }
      assert_equal 1, matches.size, "expected 1 RuntimeError report with #{error_class}, got #{reports.inspect}"
      entry = matches.sole
      assert_equal true, entry[:handled]
      assert_equal :warning, entry[:severity]
      assert_equal({ invocation_id: invocation.id, agent_id: @agent.id }, entry[:context].except(:rails))
      haystack = "#{entry[:error].message}\n#{entry[:context].except(:rails).inspect}"
      [ ENTRY_ID, VAULT_USER, SIGN_IN_NAME, SIGN_IN_URL, SECRET_ORIGIN, PASSWORD, @alice.name,
        @agent.workspace.name.presence, "https://workspace-vault.example" ].compact.each do |secret|
        assert_not_includes haystack, secret
      end
    end

    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
end
