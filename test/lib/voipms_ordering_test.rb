require "test_helper"
require_relative "../test_helpers/voipms_test_helper"

# What a phone number order asks of voip.ms, as its API names it. WebMock
# answers; nothing reaches voip.ms.
class VoipmsOrderingTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "a province's rate centres, only those with numbers to be had" do
    forms = stub_voipms(status: "success", ratecenters: [ { ratecenter: "Toronto", available: "yes" }, { ratecenter: "Ajax", available: "no" } ])

    assert_equal [ "Toronto" ], DurableAssistants::Voipms.rate_centers_in(country: "CA", region: "ON")
    assert_equal({ "method" => "getRateCentersCAN", "province" => "ON" }, forms.sole.slice("method", "province"))
  end

  test "a number is never asked for in the US: Canada is the only country" do
    stub_voipms

    assert_raises(KeyError) { DurableAssistants::Voipms.rate_centers_in(country: "US", region: "FL") }
    assert_raises(KeyError) { DurableAssistants::Voipms.numbers_in(country: "US", region: "FL", rate_center: "MIAMI") }
    assert_raises(KeyError) { DurableAssistants::Voipms.search_numbers(country: "US", starting: "305") }
    assert_not_requested :post, /voip\.ms/
  end

  test "numbers anywhere in a country, by their first digits" do
    forms = stub_voipms(status: "success", dids: [ { did: "4505550123" } ])

    assert_equal [ "4505550123" ], DurableAssistants::Voipms.search_numbers(country: "CA", starting: "4").map { it["did"] }
    assert_equal({ "method" => "searchDIDsCAN", "type" => "starts", "query" => "4" }, forms.sole.slice("method", "type", "query", "province"))
  end

  test "the account's own numbers, ten digits as an order keeps them; none is an empty list" do
    forms = stub_voipms(status: "success", dids: [ { did: "4165550100", description: "Scout" }, { did: "6475550101" } ])

    assert_equal %w[ 4165550100 6475550101 ], DurableAssistants::Voipms.account_numbers
    assert_equal({ "method" => "getDIDsInfo" }, forms.sole.slice("method", "did"))
    order = PhoneNumberOrder.create!(number: "4165550100", state: "ordered")
    assert_includes DurableAssistants::Voipms.account_numbers, order.reload.number

    stub_voipms(status: "no_did")
    assert_empty DurableAssistants::Voipms.account_numbers
  end

  test "none to be had is an empty list, not an error" do
    stub_voipms(status: "no_did")
    assert_empty DurableAssistants::Voipms.numbers_in(country: "CA", region: "ON")
  end

  test "an order names the number, where its calls go and its server; then texts are turned on" do
    forms = stub_voipms(status: "success")

    DurableAssistants::Voipms.order_number("4165550100", routing: "account:100001_agents", pop: "16")
    DurableAssistants::Voipms.enable_sms("4165550100")

    assert_equal({ "method" => "orderDID", "did" => "4165550100", "routing" => "account:100001_agents", "pop" => "16",
                   "dialtime" => "60", "cnam" => "0", "billing_type" => "1" }, forms.first.except("api_username", "api_password"))
    assert_equal({ "method" => "setSMS", "did" => "4165550100", "enable" => "1" }, forms.second.except("api_username", "api_password"))
  end

  test "texts turned on with a callback ask voip.ms to call it for each text, its braces as written, and again until it answers ok" do
    forms = stub_voipms(status: "success")

    DurableAssistants::Voipms.enable_sms("4165550100", callback: "https://x.test/sms/T?id={ID}")

    assert_equal({ "method" => "setSMS", "did" => "4165550100", "enable" => "1", "url_callback_enable" => "1",
                   "url_callback" => "https://x.test/sms/T?id={ID}", "url_callback_retry" => "1" }, forms.sole.except("api_username", "api_password"))
  end

  test "a refusal that echoes the text callback never names it, as it holds the install's token" do
    token = "callbacktokencallbacktokencallba"
    stub_voipms(status: token)

    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.enable_sms("4165550100", callback: "https://x.test/sms/#{token}?id={ID}") }
    assert_not_includes error.message, token
    assert_equal :refused, error.reason
  end

  test "a refused order raises, naming only voip.ms's status" do
    stub_voipms(status: "non_sufficient_funds")
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.order_number("4165550100", routing: "account:1", pop: "16") }
    assert_equal "voip.ms refused the request (HTTP 200; non_sufficient_funds)", error.message
    assert_equal :refused, error.reason
    assert_not error.outcome_unknown?
  end

  test "an order whose answer is lost is of unknown outcome, never a refusal" do
    stub_request(:post, /voip\.ms/).to_raise(Net::ReadTimeout)
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.order_number("4165550100", routing: "account:1", pop: "16") }
    assert error.outcome_unknown?
    assert_not_equal :refused, error.reason
  end
end
