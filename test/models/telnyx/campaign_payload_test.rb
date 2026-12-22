require "test_helper"
require "rake"

# Telnyx's 10DLC campaign filing (its CampaignRequest), built from the app's live
# words so no one types it by hand again. One test per
# element Telnyx's pages require, each naming its page (fetched 21 Dec 2026), and
# then one per reason a carrier gave for refusing an earlier filing. Nothing here,
# or in the payload, asks Telnyx anything.
class TelnyxCampaignPayloadTest < ActiveSupport::TestCase
  GUIDE = "https://support.telnyx.com/en/articles/16256133-10dlc-campaign-compliance-guide".freeze
  REQUIREMENTS = "https://support.telnyx.com/en/articles/9940291-10dlc-campaign-compliance-requirements".freeze
  FLOW = "https://support.telnyx.com/en/articles/10562019-guide-to-10dlc-message-flow-field".freeze
  KEYWORDS = "https://support.telnyx.com/en/articles/10645338-10dlc-keywords-and-confirmation-messages".freeze
  OPT_IN_FORM = "https://support.telnyx.com/en/articles/10684260-10dlc-opt-in-form".freeze
  USE_CASES = "https://support.telnyx.com/en/articles/10684248-10dlc-use-cases".freeze
  REGISTRATION = "https://developers.telnyx.com/docs/messaging/10dlc/campaign-registration.md".freeze
  SCHEMA = "https://developers.telnyx.com/api-reference/campaign/submit-campaign.md".freeze
  # CampaignRequest's properties (SCHEMA): anything else is not Telnyx's to read.
  FIELDS = %w[ ageGated autoRenewal brandId description directLending embeddedLink embeddedPhone helpKeywords helpMessage
    messageFlow mnoIds numberPool optinKeywords optinMessage optoutKeywords optoutMessage referenceId resellerId sample1
    sample2 sample3 sample4 sample5 subUsecases subscriberHelp subscriberOptin subscriberOptout tag termsAndConditions
    privacyPolicyLink termsAndConditionsLink embeddedLinkSample usecase webhookURL webhookFailoverURL ].freeze
  BRAND = "BSYNTHETIC1".freeze
  INSTALLS = [
    { name: "Acorn", url: "https://acn.test", support: "support@acn.test" },
    { name: "Example Shared", url: "https://my.example.test", support: "hi@example.test" }
  ].freeze

  setup { @install = INSTALLS.first }

  test "brandId, description and usecase, the three CampaignRequest requires (#{SCHEMA})" do
    filing = payload

    assert_equal BRAND, filing["brandId"]
    assert filing["description"].present?
    assert filing["usecase"].present?
    assert_raises(ArgumentError) { Telnyx::CampaignPayload.new(brand_id: " ") }
  end

  test "only CampaignRequest's own fields (#{SCHEMA})" do
    assert_empty payload.keys - FIELDS
  end

  test "MIXED, with two to five sub use cases from Telnyx's standard ones (#{USE_CASES}, #{REGISTRATION})" do
    filing = payload

    assert_equal "MIXED", filing["usecase"]
    assert_equal %w[ 2FA ACCOUNT_NOTIFICATION CUSTOMER_CARE ], filing["subUsecases"]
    assert_includes 2..5, filing["subUsecases"].size
  end

  test "the description, 40 to 4096 characters, names the brand and both audiences and claims no marketing (#{GUIDE}, #{REQUIREMENTS})" do
    each_install do |install|
      description = payload["description"]

      assert_includes 40..4096, description.length
      assert_includes description, install[:name]
      assert_includes description, URI(install[:url]).host
      assert_match(/customer's own cell/, description)
      assert_match(/one-time code/, description)
      assert_match(/approval requests/, description)
      assert_match(/customer's contacts/, description)
      assert_match(/first text only after/, description)
      assert_match(/brand, HELP and STOP/, description)
      assert_match(/no marketing/i, description)
      assert_no_match(/texts only the customer's own cell/, description)
    end
  end

  test "the message flow, 40 to 2048 characters, quotes the live box where a cell is given, unticked and optional (#{FLOW}, #{OPT_IN_FORM})" do
    each_install do |install|
      flow = payload["messageFlow"]
      box = ApplicationController.render(partial: "shared/texts_box",
        locals: { name: "texts", id: "texts", label_class: nil, input_class: nil, hint_class: nil })
      words = Nokogiri::HTML5.fragment(box).at("label span").text.squish

      assert_includes 40..2048, flow.length
      assert_includes flow, "\"#{words}\""
      assert_includes words, "Yes, #{install[:name]} may text me"
      assert_match(/sign-up, in Settings or on the mobile page/, flow)
      assert_match(/unticked by default/, flow)
      assert_match(/The form submits without it/, flow)
      assert_includes flow, "#{install[:url]}/sms"
    end
  end

  test "the message flow quotes the live first text after the box is ticked (#{FLOW})" do
    each_install do
      assert_includes payload["messageFlow"], "the first text after that is: \"#{Agent::IncomingText.telnyx_campaign_messages.fetch(:welcome_opt_in)}\""
    end
  end

  test "the message flow says how a contact agrees before a first text, and quotes that text from live code (#{FLOW})" do
    each_install do
      flow = payload["messageFlow"]

      assert_match(/contacts/i, flow)
      assert_match(/verbally agreed/, flow)
      assert_match(/texted the assistant first/, flow)
      assert_includes flow, "That first text opens with: \"#{Agent::FirstTextConsent.confirmation_text(sample_agent)}\""
    end
  end

  test "the message flow carries the Privacy and Terms links (#{REQUIREMENTS})" do
    each_install do |install|
      flow = payload["messageFlow"]

      assert_includes flow, "#{install[:url]}/privacy"
      assert_includes flow, "#{install[:url]}/terms"
    end
  end

  test "privacyPolicyLink and termsAndConditionsLink, from APP__URL (#{REQUIREMENTS}, #{SCHEMA})" do
    each_install do |install|
      filing = payload

      assert_equal "#{install[:url]}/privacy", filing["privacyPolicyLink"]
      assert_equal "#{install[:url]}/terms", filing["termsAndConditionsLink"]
      assert_equal true, filing["termsAndConditions"]
    end
  end

  test "one sample per sub use case, each the live text, but the customer care sample made up (#{GUIDE}: a sample message for each use case must be provided)" do
    each_install do
      filing = payload
      agent = sample_agent
      ask = ApprovalText.new(agent:, code: "4821",
        invocation: Invocation.new(conversation: Conversation.new(agent:), tool_name: "send_email", arguments: { "to" => "sam@example.com" }))

      assert_equal ApprovalPhone.new(agent:, code: "482915").code_text, filing["sample1"], "2FA"
      assert_equal ask.body("ask"), filing["sample2"], "ACCOUNT_NOTIFICATION"
      assert_equal "Robin here. Dr. Lee's office has Tue 10am or Thu 2pm open. Want me to book one? Their number: 415-555-0134.",
        filing["sample3"], "CUSTOMER_CARE: her own words, made up"
      assert_equal Agent::FirstTextConsent.confirmation_text(agent), filing["sample4"], "a contact's first text"
      assert_equal ask.screen_text(Telnyx::CampaignPayload::SAMPLE_TOKEN), filing["sample5"], "the text with a link"
      assert_equal %w[ sample1 sample2 sample3 sample4 sample5 ], filing.keys.grep(/\Asample\d\z/).sort, "five, the fifth the text with a link"
      assert_operator filing.keys.grep(/\Asample\d\z/).size, :>=, filing["subUsecases"].size
    end
  end

  test "a contact's first text says whose assistant texts them, the customer by name" do
    assert_equal "Acorn: you'll get texts from Dana Reyes's assistant at acn.test. Msg frequency varies. " \
      "Msg & data rates may apply. Reply HELP for help, STOP to opt out.", payload["sample4"]
  end

  # Another install's longer name and host can put a contact's first text past one SMS: the app then sends it
  # whole, with her words, as one text (Agent::FirstTextConsent.together).
  test "each sample is plain GSM-7, and each of Acorn's one text of 160 characters at most (#{GUIDE})" do
    each_install do |install|
      samples.each do |sample|
        assert DurableAssistants::Voipms.send(:gsm7?, sample), "plain GSM-7: #{sample}"
        if install == INSTALLS.first || sample != payload["sample4"]
          assert_operator sample.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT, sample
        else
          assert Agent::FirstTextConsent.together(sample_agent, "Her words."), "past one SMS, it goes whole: #{sample}"
        end
      end
    end
  end

  test "each sample the app words names the brand or its site; her own answer is hers (#{GUIDE}: consistent with brand, campaign description and website)" do
    each_install do |install|
      payload.values_at("sample1", "sample2", "sample4", "sample5").each { assert_match(/#{Regexp.escape(install[:name])}|#{Regexp.escape(URI(install[:url]).host)}/, it) }
    end
  end

  test "the approval request sample opens with the brand, as the app sends it" do
    each_install do |install|
      assert payload["sample2"].start_with?("#{install[:name]}: "), payload["sample2"]
    end
  end

  test "opt-out language in at least one sample (#{GUIDE})" do
    each_install do
      assert samples.any? { it.include?("STOP to opt out") }
    end
  end

  test "an embedded link, its sample, and a sample that carries it; an embedded phone number, and a sample that carries one (#{GUIDE})" do
    each_install do |install|
      filing = payload

      assert_equal true, filing["embeddedLink"]
      assert filing["embeddedLinkSample"].start_with?("#{install[:url]}/screen_passes/"), filing["embeddedLinkSample"]
      assert samples.any? { it.include?(filing["embeddedLinkSample"]) }
      assert_equal true, filing["embeddedPhone"]
      assert samples.any? { it.match?(/\b\d{3}-\d{3}-\d{4}\b/) }
    end
  end

  test "keywords, comma separated without space, from the live words (#{SCHEMA})" do
    filing = payload

    assert_equal Agent::IncomingText::START.join(","), filing["optinKeywords"]
    assert_equal Agent::IncomingText::FILED_STOP.join(","), filing["optoutKeywords"]
    assert_equal Agent::IncomingText::HELPED.keys.join(","), filing["helpKeywords"]
    filing.values_at("optinKeywords", "optoutKeywords", "helpKeywords").each { assert_no_match(/\s/, it) }
  end

  test "the opt-in message is the live one: brand, HELP, frequency, rates and STOP (#{KEYWORDS}, #{GUIDE})" do
    each_install do |install|
      message = payload["optinMessage"]

      assert_equal Agent::IncomingText.telnyx_campaign_messages.fetch(:optin_message), message
      assert message.start_with?("#{install[:name]}: ")
      assert_match(/Reply HELP for help/, message)
      assert_match(/Msg frequency varies/, message)
      assert_match(/Msg & data rates may apply/, message)
      assert_match(/STOP to opt out/, message)
    end
  end

  test "the help message is the live one: brand and where to get help (#{KEYWORDS}, #{GUIDE})" do
    each_install do |install|
      message = payload["helpMessage"]

      assert_equal Agent::IncomingText.telnyx_campaign_messages.fetch(:help_message), message
      assert message.start_with?("#{install[:name]}: ")
      assert_includes message, "Help: #{install[:support]}"
    end
  end

  test "the opt-out message is the live one: brand and no more texts (#{KEYWORDS}, #{GUIDE})" do
    each_install do |install|
      message = payload["optoutMessage"]

      assert_equal Agent::IncomingText.telnyx_campaign_messages.fetch(:optout_message), message
      assert message.start_with?("#{install[:name]}: ")
      assert_match(/won't get more texts/, message)
    end
  end

  test "the campaign's attributes: opt-in, opt-out and help, and nothing age gated, lent or pooled (#{GUIDE}, #{SCHEMA})" do
    filing = payload

    assert_equal [ true, true, true ], filing.values_at("subscriberOptin", "subscriberOptout", "subscriberHelp")
    assert_equal [ false, false, false ], filing.values_at("ageGated", "directLending", "numberPool")
    assert_equal true, filing["autoRenewal"]
  end

  test "no install name, address or secret of its own: what Telnyx is given changes with APP__NAME and APP__URL alone" do
    with_setting(:telnyx, :api_key, "SyntheticTelnyxKeyForTests") do
      one, other = INSTALLS.map { |install| (@install = install) && payload.to_json }

      assert_not_includes one, "SyntheticTelnyxKeyForTests"
      assert_not_includes one, "my.example.test"
      assert_not_includes other, "acn.test"
      assert_not_includes other, "Acorn:"
    end
  end

  test "it needs the install's address" do
    with_install(@install) do
      with_setting(:app, :url, nil) do
        assert_raises(ArgumentError) { Telnyx::CampaignPayload.new(brand_id: BRAND).to_h }
      end
    end
  end

  test "telnyx:campaign_payload prints the filing as JSON and asks Telnyx nothing" do
    with_install(@install) do
      output, errors, exited = run_task(BRAND_ID: BRAND)

      assert_nil exited
      assert_empty errors
      assert_equal payload, JSON.parse(output)
      assert_not_requested :any, /telnyx/
    end
  end

  test "telnyx:campaign_payload refuses without a BRAND_ID" do
    output, errors, exited = run_task(BRAND_ID: nil)

    assert exited, "it exits"
    assert_not exited.success?
    assert_empty output
    assert_equal "Nothing printed: a BRAND_ID is needed: the brand's Telnyx id.\n", errors
  end

  # Production logs to STDOUT (config/environments/production.rb), so `bin/rails telnyx:campaign_payload > filing.json`
  # must find nothing but the filing there.
  test "telnyx:campaign_payload writes the filing alone to stdout: a log line, a warning or a stray write while it builds go to stderr" do
    # A sink on STDOUT beside the test's log, as production's: the same logger, so no subscriber that kept it keeps the sink.
    original, sink = Telnyx::CampaignPayload.instance_method(:to_json), ActiveSupport::Logger.new(STDOUT)
    Rails.logger.broadcast_to(sink)
    Telnyx::CampaignPayload.define_method(:to_json) do |*args|
      Rails.logger.warn("a log line")
      puts "a stray puts"
      warn "a warning"
      STDOUT.write("a write to the process's stdout\n")
      original.bind_call(self, *args)
    end

    output, errors, exited = with_install(@install) { run_task(BRAND_ID: BRAND) }

    assert_nil exited
    assert_equal payload, JSON.parse(output), "stdout parses whole: #{output}"
    [ "a log line", "a stray puts", "a warning", "a write to the process's stdout" ].each { assert_includes errors, it }
  ensure
    Telnyx::CampaignPayload.define_method(:to_json, original)
    Rails.logger.stop_broadcasting_to(sink)
  end

  # One test per reason a carrier gave for refusing an earlier filing, as they arrive.

  test "CK4RQMM, MNO_REJECTED with Code 611 on the opt-in, opt-out and HELP texts: each carries every element #{GUIDE} requires, in one SMS" do
    each_install do |install|
      filing = payload
      brand = "#{install[:name]}: "

      optin = filing["optinMessage"]
      assert optin.start_with?(brand), "opt-in, brand name: #{optin}"
      assert_match(/Reply HELP for help/, optin, "opt-in, how to get help")
      assert_match(/Msg frequency varies\./, optin, "opt-in, message frequency")
      assert_match(/Msg & data rates may apply\./, optin, "opt-in, message and data rates")
      assert_match(/STOP to opt out\./, optin, "opt-in, how to opt out")

      welcome = Agent::IncomingText.telnyx_campaign_messages.fetch(:welcome_opt_in)
      assert_includes filing["messageFlow"], welcome, "the confirmation text, as the message flow quotes it"
      assert welcome.start_with?(brand), "confirmation, brand name: #{welcome}"
      assert_match(/Reply HELP for help/, welcome, "confirmation, how to get help")
      assert_match(/Msg frequency varies\./, welcome, "confirmation, message frequency")
      assert_match(/Msg & data rates may apply\./, welcome, "confirmation, message and data rates")
      assert_match(/STOP to opt out\./, welcome, "confirmation, how to opt out")

      optout = filing["optoutMessage"]
      assert optout.start_with?(brand), "opt-out, brand name: #{optout}"
      assert_match(/you won't get more texts from this number/, optout, "opt-out, confirmed, and no further messages")

      help = filing["helpMessage"]
      assert help.start_with?(brand), "help, brand name: #{help}"
      assert_match(/Help: #{Regexp.escape(install[:support])}\./, help, "help, customer care contact")

      [ optin, welcome, optout, help ].each do |text|
        assert DurableAssistants::Voipms.send(:gsm7?, text), "plain GSM-7: #{text}"
        assert_operator text.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT, text
      end
    end
  end

  private
    def payload = with_install(@install) { JSON.parse(Telnyx::CampaignPayload.new(brand_id: BRAND).to_json) }
    def sample_agent = Agent.new(name: "Robin", user: User.new(name: "Dana Reyes"), workspace: Workspace.new(name: "Sample"))
    def samples = payload.values_at("sample1", "sample2", "sample3", "sample4", "sample5").compact

    def each_install
      INSTALLS.each do |install|
        @install = install
        with_install(install) { yield install }
      end
    end

    def with_install(install, &)
      with_setting(:app, :name, install[:name]) do
        with_setting(:app, :url, install[:url]) do
          with_setting(:app, :support_address, install[:support], &)
        end
      end
    end

    # What it printed, what it said on stderr, and how it exited (nil when it didn't), caught at the process's
    # level (capture_subprocess_io), once: a capture within another deadlocks on Minitest's lock (#1694 at 4340b834a611).
    def run_task(**env)
      Rails.application.load_tasks unless Rake::Task.task_defined?("telnyx:campaign_payload")
      saved = ENV["BRAND_ID"]
      env.each { |key, value| value.nil? ? ENV.delete(key.to_s) : ENV[key.to_s] = value }
      exited = nil
      output, errors = capture_subprocess_io do
        Rake::Task["telnyx:campaign_payload"].execute
      rescue SystemExit => exit
        exited = exit
      end
      [ output, errors, exited ]
    ensure
      saved.nil? ? ENV.delete("BRAND_ID") : ENV["BRAND_ID"] = saved
    end
end
