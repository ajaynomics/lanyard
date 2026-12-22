require "test_helper"

# Single source of truth for Telnyx 10DLC campaign messages (Code 611):
# optinMessage (START/UNSTOP), optoutMessage (STOP), helpMessage (HELP), and
# initial welcome confirmation (Agent::Welcome::OPT_IN). Every opt-in/confirmation
# MT must carry all five Code 611 disclosures in one plain GSM-7 SMS (<= 160 chars)
# across both Acorn and the longest live install configuration.
class Agent::IncomingTextComplianceTest < ActiveSupport::TestCase
  LIVE_CONFIGS = [
    { app: "Acorn", url: "https://acn.test", support: "support@acn.test" },
    { app: "Example Shared", url: "https://my.example.test", support: "hi@example.test" }
  ].freeze

  test "STARTED is a single GSM-7 SMS carrying all five Code 611 disclosures across live installs" do
    assert_equal 1, Agent::IncomingText::STARTED.size, "START/UNSTOP sends one compliant SMS"

    LIVE_CONFIGS.each do |cfg|
      with_install(cfg) do
        messages = Agent::IncomingText.telnyx_campaign_messages

        # Exact single-source-of-truth match between helper, constants, and Telnyx rules.
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::STARTED.sole), messages[:optin_message]
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_STOPPED), messages[:optout_message]
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::OWNERS_HELPED), messages[:help_message]
        assert_equal Agent::IncomingText.fill(Agent::Welcome::OPT_IN), messages[:welcome_opt_in]

        %w[ US CA ].each do |country|
          start_rule = Agent::IncomingText::TELNYX_RULES.find { it[:op] == "start" && it[:country_code] == country }
          assert_equal messages[:optin_message], Agent::IncomingText.fill(start_rule[:resp_text]),
            "Telnyx #{country} START rule matches optin_message verbatim"
        end
        us_stop = Agent::IncomingText::TELNYX_RULES.find { it[:op] == "stop" && it[:country_code] == "US" }
        assert_equal messages[:optout_message], Agent::IncomingText.fill(us_stop[:resp_text])

        # Every opt-in / confirmation MT must include all five Code 611 disclosures in one GSM-7 SMS.
        [ messages[:optin_message], messages[:welcome_opt_in] ].each do |text|
          assert_includes text, cfg[:app], "brand name: #{text}"
          assert_match(/Reply HELP for help/i, text, "HELP keyword: #{text}")
          assert_match(/STOP to opt out/i, text, "STOP opt-out: #{text}")
          assert_match(/Msg frequency varies\./i, text, "message frequency: #{text}")
          assert_match(/Msg & data rates may apply\./i, text, "associated fees: #{text}")
          assert DurableAssistants::Voipms.send(:gsm7?, text), "plain GSM-7: #{text}"
          assert DurableAssistants::Voipms.sms?(text), "single SMS: #{text}"
          assert_operator text.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT, "length <= 160: #{text} (#{text.length})"
        end

        # Opt-out and HELP messages also remain single GSM-7 SMS.
        [ messages[:optout_message], messages[:help_message] ].each do |text|
          assert_includes text, cfg[:app]
          assert DurableAssistants::Voipms.send(:gsm7?, text), "plain GSM-7: #{text}"
          assert DurableAssistants::Voipms.sms?(text), "single SMS: #{text}"
          assert_operator text.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT, "length <= 160: #{text} (#{text.length})"
        end
      end
    end
  end

  private
    def with_install(cfg, &)
      with_setting(:app, :name, cfg[:app]) do
        with_setting(:app, :url, cfg[:url]) do
          with_setting(:app, :support_address, cfg[:support], &)
        end
      end
    end
end
