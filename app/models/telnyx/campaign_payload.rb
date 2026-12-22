# The install's 10DLC campaign filing with Telnyx (its CampaignRequest, POST
# /v2/10dlc/campaignBuilder), built from the app's live words so no one types it by
# hand: the box agreeing to texts (shared/texts_box), the
# keyword answers (Agent::IncomingText.telnyx_campaign_messages), the first texts
# (Agent::Welcome::OPT_IN, Agent::FirstTextConsent), real texts for samples, and
# the install's name and address (APP__NAME, APP__URL). It only builds the filing;
# bin/rails telnyx:campaign_payload prints it. Nothing here asks Telnyx anything.
#
# Telnyx's rules for each field, by page, are its test's (Telnyx::CampaignPayloadTest).
class Telnyx::CampaignPayload
  USECASE = "MIXED".freeze
  # The codes a person asks for; approval requests and account notices; her assistant's messages.
  SUB_USECASES = %w[ 2FA ACCOUNT_NOTIFICATION CUSTOMER_CARE ].freeze
  # The approved words: both audiences, the customer and the customer's contacts.
  DESCRIPTION = "%{app} (%{site}) gives each customer an AI assistant that works for them by email, text and phone. " \
    "Its texts go to two audiences. The customer's own cell gets a one-time code they ask for to confirm it and, " \
    "only if they tick an optional box, approval requests for actions their assistant wants to take, account notices " \
    "and messages from their assistant. The customer's contacts, such as clients, crew and suppliers, get texts the " \
    "customer approved about business with them, and answers to texts they send. A contact who has not texted the " \
    "assistant gets a first text only after the customer confirms that contact verbally agreed to texts, and that " \
    "first text carries the brand, HELP and STOP. The campaign sends no marketing.".freeze
  # An answer from her assistant, made up: her answers are her own words each time, so no template in the app is
  # one. It is as the app sends one: her words alone, no brand or STOP added. Its phone number
  # is the embedded phone's sample (embeddedPhone): her answers may carry one.
  CUSTOMER_CARE = "Robin here. Dr. Lee's office has Tue 10am or Thu 2pm open. Want me to book one? " \
    "Their number: 415-555-0134.".freeze
  # The made-up names, codes and link token in the samples drawn from live texts: her name, and her customer's,
  # whose assistant a contact's first text says she is (Agent::FirstTextConsent.whose).
  SAMPLE_AGENT = "Robin".freeze
  SAMPLE_CUSTOMER = "Dana Reyes".freeze
  SAMPLE_PHONE_CODE = "482915".freeze
  SAMPLE_APPROVAL_CODE = "4821".freeze
  SAMPLE_TOKEN = "Hq7XwKmZbTfRsVnLpGcYdJeA8uWkMbNxQrTzSvFg".freeze # gitleaks:allow, a made-up ScreenPass token

  def initialize(brand_id:)
    @brand_id = brand_id.to_s.strip
    raise ArgumentError, "a BRAND_ID is needed: the brand's Telnyx id" if @brand_id.empty?
  end

  def to_h
    raise ArgumentError, "APP__URL is needed: the filing's links are the install's own" if url.blank?
    messages = Agent::IncomingText.telnyx_campaign_messages
    {
      brandId: @brand_id,
      usecase: USECASE,
      subUsecases: SUB_USECASES,
      description: fill(DESCRIPTION),
      messageFlow: message_flow(messages),
      **samples,
      embeddedLink: true,
      embeddedLinkSample: screen_link,
      embeddedPhone: true,
      optinKeywords: Agent::IncomingText::START.join(","),
      optoutKeywords: Agent::IncomingText::FILED_STOP.join(","),
      helpKeywords: Agent::IncomingText::HELPED.keys.join(","),
      optinMessage: messages.fetch(:optin_message),
      optoutMessage: messages.fetch(:optout_message),
      helpMessage: messages.fetch(:help_message),
      subscriberOptin: true,
      subscriberOptout: true,
      subscriberHelp: true,
      ageGated: false,
      directLending: false,
      numberPool: false,
      autoRenewal: true,
      termsAndConditions: true,
      privacyPolicyLink: "#{url}/privacy",
      termsAndConditionsLink: "#{url}/terms"
    }
  end

  def to_json(*) = JSON.pretty_generate(to_h)

  private
    def url = DurableAssistants.config(:app, :url).to_s.chomp("/").presence
    def fill(words) = Agent::IncomingText.fill(words)

    # Telnyx's digital opt-in, with the box's words as everyone who gives a cell reads them, and a
    # contact's way in: texting first, or the customer's confirming, on approving the text, that they agreed.
    def message_flow(messages)
      "Customers opt in on the web at #{url}. After signing in, a customer gives their cell at sign-up, in Settings " \
        "or on the mobile page. A public copy of that form, which sends nothing, is at #{url}/sms. " \
        "Beside the cell field is an optional box, unticked by default, that " \
        "reads: \"#{box}\". The form submits without it. We text the one-time code the customer asks for to confirm " \
        "the cell. Only if the box is ticked, the first text after that is: \"#{messages.fetch(:welcome_opt_in)}\". " \
        "Unticked, we text only that code and answers to texts the customer sends. The customer's contacts: the " \
        "assistant texts a contact who has not texted the assistant first only after the customer, approving that " \
        "text, confirms the contact verbally agreed to receive texts. That first text opens with: " \
        "\"#{Agent::FirstTextConsent.confirmation_text(agent)}\". A contact who texted the assistant first gets answers. " \
        "Privacy: #{url}/privacy. Terms: #{url}/terms."
    end

    def box
      html = ApplicationController.render(partial: "shared/texts_box",
        locals: { name: "texts", id: "texts", label_class: nil, input_class: nil, hint_class: nil })
      Nokogiri::HTML5.fragment(html).at("label span").text.squish
    end

    # One per sub use case, each as the app sends it: the code confirming a cell, an approval request, an
    # answer from her assistant; then a contact's first text, and the text with a link.
    def samples
      ask = ApprovalText.new(agent:, code: SAMPLE_APPROVAL_CODE,
        invocation: Invocation.new(conversation: Conversation.new(agent:), tool_name: "send_email", arguments: { "to" => "sam@example.com" }))
      { sample1: ApprovalPhone.new(agent:, code: SAMPLE_PHONE_CODE).code_text, sample2: ask.body("ask"),
        sample3: CUSTOMER_CARE, sample4: Agent::FirstTextConsent.confirmation_text(agent), sample5: ask.screen_text(SAMPLE_TOKEN) }
    end

    # Her, for her samples: no record, nothing saved.
    def agent = @agent ||= Agent.new(name: SAMPLE_AGENT, user: User.new(name: SAMPLE_CUSTOMER), workspace: Workspace.new(name: "Sample"))

    def screen_link = "#{url}#{Rails.application.routes.url_helpers.screen_pass_path(SAMPLE_TOKEN)}"
end
