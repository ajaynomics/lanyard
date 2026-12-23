require "test_helper"

# One Telnyx messaging profile per number, so a STOP to one
# assistant's number blocks that number alone, not every number on a shared
# profile. Telnyx.give_profile(number) makes the profile, sets its opt-out and
# opt-in rules in the approved words, and moves the number onto it without
# touching 10DLC registration (so numbers can be assigned before campaign
# approval). Telnyx.register_on_campaign(number) attaches the number to the
# install's 10DLC campaign (TELNYX__CAMPAIGN_ID) separately once approved.
# Every request here is a WebMock stub at a fictional number; the campaign id
# is a stand-in, never a real one.
class TelnyxProfileTest < ActiveSupport::TestCase
  Telnyx = DurableAssistants::Telnyx
  API = "https://api.telnyx.com/v2"
  NUMBER = "8025550162"
  CAMPAIGN = "synthetic-campaign-for-tests"
  CAMPAIGNS = %r{\A#{API}/10dlc/phone_number_campaigns}
  # The filed keywords (10DLC campaign): every stop word blocks, in each country Telnyx reads.
  FILED_STOP = %w[ STOP STOPALL UNSUBSCRIBE CANCEL END QUIT REVOKE OPTOUT ARRET ].freeze
  FILED_START = %w[ START UNSTOP ].freeze

  setup do
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(api_key: "SyntheticTelnyxKeyForTests", pool: [ NUMBER ], campaign_id: CAMPAIGN)
    @requests = []
    @recording = ->(request, _) { @requests << request if request.uri.host == "api.telnyx.com" }
    WebMock.after_request(&@recording)
    @profile = stub_request(:post, "#{API}/messaging_profiles").to_return(status: 200, body: { data: { id: "profile-1" } }.to_json)
    @rules = stub_request(:post, "#{API}/messaging_profiles/profile-1/autoresp_configs").to_return(status: 200, body: { data: { id: "rule" } }.to_json)
    @move = stub_request(:patch, %r{\A#{API}/messaging_phone_numbers/(\+|%2B)1#{NUMBER}\z}).to_return(status: 200, body: { data: { messaging_profile_id: "profile-1" } }.to_json)
  end

  teardown do
    WebMock::CallbackRegistry.callbacks.reject! { it[:block] == @recording }
    Rails.application.config.x.telnyx.replace(@previous)
  end

  test "a number gets a profile of its own, AI opt-out detection off, its webhook the app's, and is moved onto it without touching 10DLC" do
    Rails.application.config.x.telnyx.delete(:campaign_id)

    assert_equal "profile-1", with_setting(:app, :url, "https://ajent.example.test") { Telnyx.give_profile(NUMBER) }

    created = body_of(@requests.find { it.method == :post && it.uri.path == "/v2/messaging_profiles" })
    assert_equal false, created.dig("features", "ai_opt_out_detection_enabled"), "only the filed words block (Telnyx case #1044416)"
    assert_equal "https://ajent.example.test/telnyx/texts", created["webhook_url"]
    assert_includes created["whitelisted_destinations"], "US"
    assert_includes created["whitelisted_destinations"], "CA"
    moved = @requests.find { it.method == :patch }
    assert_equal "profile-1", body_of(moved)["messaging_profile_id"]
    assert_empty @requests.select { campaign?(it) }, "profile creation never attaches a 10DLC campaign"
  end

  test "its opt-out and opt-in rules are the filed texts, per country, every filed word, and no HELP rule" do
    with_setting(:app, :name, "Acorn") { with_setting(:app, :support_address, "support@acn.test") { Telnyx.give_profile(NUMBER) } }

    rules = @requests.select { it.uri.path == "/v2/messaging_profiles/profile-1/autoresp_configs" }.map { body_of(it) }
    assert_equal [
      { "op" => "start", "country_code" => "CA", "keywords" => FILED_START,
        "resp_text" => "Acorn: texts from this number are back on. Msg frequency varies. Msg & data rates may apply. Reply HELP for help, STOP to opt out." },
      { "op" => "start", "country_code" => "US", "keywords" => FILED_START,
        "resp_text" => "Acorn: texts from this number are back on. Msg frequency varies. Msg & data rates may apply. Reply HELP for help, STOP to opt out." },
      { "op" => "stop", "country_code" => "CA", "keywords" => FILED_STOP,
        "resp_text" => "Acorn: no more texts from this number. Reply START to resume. Plus de textos de ce numéro. Répondez START pour les réactiver. Help/Aide: support@acn.test" },
      { "op" => "stop", "country_code" => "US", "keywords" => FILED_STOP,
        "resp_text" => "Acorn: you won't get more texts from this number. Reply START to get them again. Help: support@acn.test" }
    ], rules.map { it.slice("op", "country_code", "keywords", "resp_text") }.sort_by { it.values_at("op", "country_code") }
    assert rules.none? { it["op"] == "info" }, "HELP stays the app's"
    rules.each do |rule|
      assert DurableAssistants::Voipms.send(:gsm7?, rule["resp_text"]), rule["resp_text"]
      assert_operator rule["resp_text"].length, :<=, DurableAssistants::Voipms::GSM7_LIMIT, "one SMS: #{rule["resp_text"]}"
    end
  end

  test "register_on_campaign attaches a number not yet on the install's campaign, once" do
    stub_request(:get, CAMPAIGNS).to_return(status: 404, body: { errors: [ { code: "10005" } ] }.to_json)
    attached = { phoneNumber: "+1#{NUMBER}", campaignId: CAMPAIGN, assignmentStatus: "ASSIGNED" }.to_json
    stub_request(:post, CAMPAIGNS).to_return(status: 200, body: attached)
    stub_request(:put, CAMPAIGNS).to_return(status: 200, body: attached)

    Telnyx.register_on_campaign(NUMBER)

    attaches = campaign_writes
    assert_equal [ :post ], attaches.map(&:method), "attached once, as a new link"
    assert_equal({ "phoneNumber" => "+1#{NUMBER}", "campaignId" => CAMPAIGN }, body_of(attaches.sole).slice("phoneNumber", "campaignId"))
  end

  test "register_on_campaign moves a number on another campaign onto the install's" do
    on_campaign("another-campaign")
    stub_request(:post, CAMPAIGNS).to_return(status: 200, body: { campaignId: CAMPAIGN }.to_json)
    stub_request(:put, CAMPAIGNS).to_return(status: 200, body: { campaignId: CAMPAIGN }.to_json)

    Telnyx.register_on_campaign(NUMBER)

    assert_equal [ :put ], campaign_writes.map(&:method), "moved once, to the install's"
  end

  test "register_on_campaign does not attach a number already on the install's campaign" do
    on_campaign(CAMPAIGN)

    Telnyx.register_on_campaign(NUMBER)

    assert_equal 1, @requests.count { it.method == :get && campaign?(it) }, "the campaign was read"
    assert_empty campaign_writes
  end

  test "register_on_campaign raises loudly when Telnyx refuses the attach" do
    stub_request(:get, CAMPAIGNS).to_return(status: 404, body: { errors: [ { code: "10005" } ] }.to_json)
    stub_request(:post, CAMPAIGNS).to_return(status: 422, body: { errors: [ { code: "10015" } ] }.to_json)
    stub_request(:put, CAMPAIGNS).to_return(status: 422, body: { errors: [ { code: "10015" } ] }.to_json)

    assert_raises(DurableAssistants::Carrier::Error) { Telnyx.register_on_campaign(NUMBER) }
  end

  test "register_on_campaign raises before any request when no campaign is configured" do
    Rails.application.config.x.telnyx.delete(:campaign_id)

    assert_raises(DurableAssistants::Carrier::Error) { Telnyx.register_on_campaign(NUMBER) }
    assert_empty @requests
  end

  private
    def on_campaign(id)
      stub_request(:get, CAMPAIGNS).to_return(status: 200,
        body: { phoneNumber: "+1#{NUMBER}", campaignId: id, assignmentStatus: "ASSIGNED" }.to_json)
    end

    def body_of(request) = JSON.parse(request.body)

    # By path: WebMock's recorded URI names the port (api.telnyx.com:443), which CAMPAIGNS doesn't.
    def campaign?(request) = request.uri.path.start_with?("/v2/10dlc/phone_number_campaigns")

    def campaign_writes = @requests.select { it.method != :get && campaign?(it) }
end
