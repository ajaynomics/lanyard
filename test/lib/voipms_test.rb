require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"
require_relative "../test_helpers/voipms_test_helper"

class VoipmsTest < ActiveSupport::TestCase
  include VoipmsTestHelper, AgentTestHelper, PassboltTestHelper

  setup { install_voipms_settings }
  teardown do
    remove_fake_passbolt
    remove_voipms_settings
  end

  test "a short text goes as SMS, by a multipart POST, with the password in the body and never the URL" do
    forms = stub_voipms
    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")

    assert_requested(:post, "https://voip.ms/api/v1/rest.php", times: 1) { it.uri.query.nil? && it.headers["Content-Type"].start_with?("multipart/form-data; boundary=") }
    assert_equal({ "api_username" => "texts@example.com", "api_password" => "synthetic-api-password", "method" => "sendSMS",
                   "did" => "6475550123", "dst" => "4165550199", "message" => "On my way." }, forms.sole)
  end

  test "the balance is the install account's current balance, in dollars" do
    forms = stub_voipms({ status: "success", balance: { current_balance: "32.686208" } })

    assert_in_delta 32.686208, DurableAssistants::Voipms.balance
    assert_equal "getBalance", forms.sole["method"]
  end

  test "a balance answer without a current balance raises rather than reading as zero" do
    stub_voipms({ status: "success", balance: {} })

    assert_raises(TypeError) { DurableAssistants::Voipms.balance }
  end

  test "route_calls sends setDIDRouting for sys:noservice and vm:<digits>" do
    forms = stub_voipms(status: "success")

    DurableAssistants::Voipms.route_calls("6505550142", routing: "sys:noservice")
    DurableAssistants::Voipms.route_calls("6505550142", routing: "vm:1234")

    assert_equal [
      { "api_username" => "texts@example.com", "api_password" => "synthetic-api-password",
        "method" => "setDIDRouting", "did" => "6505550142", "routing" => "sys:noservice" },
      { "api_username" => "texts@example.com", "api_password" => "synthetic-api-password",
        "method" => "setDIDRouting", "did" => "6505550142", "routing" => "vm:1234" }
    ], forms
  end

  test "route_calls refuses any routing other than sys:noservice or vm:<digits> before any HTTP" do
    stub_voipms(status: "success")

    [ "account:100001_agents", "fwd:6505550100", "sys:busy", "vm:", "vm:abc",
      "vm:1234\n", "sys:noservice\n", " vm:1234", "", nil, 1234, :"sys:noservice" ].each do |bad|
      assert_raises(DurableAssistants::Voipms::InvalidRouting, bad.inspect) do
        DurableAssistants::Voipms.route_calls("6505550142", routing: bad)
      end
    end
    assert_not_requested :any, /voip\.ms/
  end

  test "route_calls fails loudly on a voip.ms API error with no retry" do
    forms = stub_voipms(status: "ip_not_enabled")

    error = assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.route_calls("6505550142", routing: "sys:noservice")
    end
    assert_equal :refused, error.reason
    assert_equal "ip_not_enabled", error.status
    assert_equal 1, forms.size, "must not retry setDIDRouting"
  end

  TABLE = "Your table for four is booked for 7:30 tonight. Ask for the window seat when you arrive, and call the front desk " \
    "if the train is late; they hold a table 15 minutes. See you"

  # Live, December 2026: voip.ms dropped numbered 160-character parts, so a text past one SMS is standalone SMS.
  test "up to 70 characters a text goes as one SMS, unnumbered" do
    forms = stub_voipms
    body = "Your dentist is now Friday at 10. I put it on your calendar for you!!!"
    assert_equal 70, body.length

    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: body)
    assert_equal [ [ "sendSMS", body ] ], forms.map { it.values_at("method", "message") }
    assert DurableAssistants::Voipms.sms?("a" * 70)
  end

  # Live, Dec 6: part 1 of a two-part approval ask was taken by voip.ms and never reached the phone.
  test "any text in GSM-7 up to 160 arrives whole as one text, not only her reply" do
    forms = stub_voipms
    body = "Allow Assistant to send the quote to Sam Lee for the Thursday kitchen job? Reply YES 4821 or NO."
    assert_operator body.length, :>, 70

    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body)
    assert_equal [ [ "sendSMS", body ] ], forms.map { it.values_at("method", "message") }

    forms.clear
    body = ("Tuesday at 2 works for Sam. " * 6)[0, 160]
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body)
    assert_equal [ body ], texts_in(forms)
  end

  NUMBERED = [ "1. Lundi : plombier chez Marc a 9 h, cuisine.", "2. Mardi : devis pour la salle de bain des Roy.",
    "3. Mercredi : facture envoyee a Mme Caron.", "4. Jeudi : rien de prevu, journee libre.",
    "5. Vendredi : livraison du bois vers 14 h.", "6. Samedi : rappeler le client de Laval." ].freeze

  test "a 172-character text goes whole as one MMS, with no pause" do
    forms = stub_voipms
    assert_equal 172, TABLE.length

    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: TABLE)
    assert_equal [ [ "sendMMS", TABLE ] ], forms.map { it.values_at("method", "message") }
    assert_empty @voipms_pauses
  end

  test "a numbered multi-line reply goes whole as one MMS, keeping all lines and numbers intact" do
    forms = stub_voipms
    body = NUMBERED.join("\n")
    assert_operator body.length, :>, 160

    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: body)
    assert_equal [ [ "sendMMS", body ] ], forms.map { it.values_at("method", "message") }
    assert_empty @voipms_pauses
  end

  # A text arrives whole as one SMS while it fits: typographic quotes, dashes and ellipses fold to
  # GSM-7 so they never push a short text past one SMS into MMS.
  test "a 90-character reply with a curly apostrophe goes as one SMS, the apostrophe straight" do
    forms = stub_voipms
    body = "I’ve booked the dentist for Friday at 10, and moved your call with Sam to Monday morning!!"
    assert_equal 90, body.length

    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body)
    assert_equal [ [ "sendSMS", body.tr("’", "'") ] ], forms.map { it.values_at("method", "message") }
  end

  test "quotes, dashes, an ellipsis and a non-breaking space go as their GSM-7 forms, in one SMS" do
    forms = stub_voipms
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: "‘Yes’ – “maybe” — later on…")
    assert_equal [ [ "sendSMS", %('Yes' - "maybe" - later on...) ] ], forms.map { it.values_at("method", "message") }
  end

  test "a 160-character GSM-7 reply goes as one SMS" do
    forms = stub_voipms
    body = ("Tuesday at 2 works for Sam. " * 6)[0, 160]
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body)
    assert_equal [ [ "sendSMS", body ] ], forms.map { it.values_at("method", "message") }
  end

  # The welcome's confirmation (at acn.test) and the STOP and START answers are GSM-7 past 70, one SMS each.
  test "the welcome and the STOP and START answers stay one SMS each, and of at most 70 but the longer filed four" do
    longer = [ format(Agent::Welcome::OPT_IN, app: "Acorn", site: "acn.test"), Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_STOPPED),
      Agent::IncomingText.fill(Agent::IncomingText::FRENCH_STOPPED), *Agent::IncomingText::STARTED.map { Agent::IncomingText.fill(it) } ]
    texts = [ *longer, *Agent::IncomingText::STOPPED.values.map { Agent::IncomingText.fill(it) }, *Agent::IncomingText::STARTED.map { Agent::IncomingText.fill(it) } ]
    assert texts.any?
    texts.each { assert DurableAssistants::Voipms.sms?(it), it }
    assert (texts - longer).all? { it.length <= DurableAssistants::Voipms::SMS_LIMIT }
    longer.each { assert_operator it.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT }
  end

  # The French STOP and the Code 611 START reply fit one GSM-7 SMS at the longest live app name.
  # é is GSM-7; a curly ’ or a non-breaking space would not be.
  test "the French STOP and START replies fit one GSM-7 SMS at the longest live app name, and read as filed on acn.test" do
    [ Agent::IncomingText::FRENCH_STOPPED, *Agent::IncomingText::STARTED ].each do |words|
      text = format(words, app: "Example Shared", support: "support@acn.test")
      assert DurableAssistants::Voipms.send(:gsm7?, text), text
      assert DurableAssistants::Voipms.sms?(text), text
      assert_no_match(/[\u2019\u00a0]/, text)
    end
    assert_equal "Acorn: plus de textos de ce numéro. Répondez START pour les réactiver. Aide : support@acn.test",
      format(Agent::IncomingText::FRENCH_STOPPED, app: "Acorn", support: "support@acn.test")
    assert_equal "Acorn: texts from this number are back on. Msg frequency varies. Msg & data rates may apply. Reply HELP for help, STOP to opt out.",
      format(Agent::IncomingText::STARTED.sole, app: "Acorn", support: "support@acn.test")
  end

  test "this test file names no private live install" do
    forbidden = Regexp.new(
      Regexp.union(
        [ "lanyard", "io.test" ].join("."),
        [ "josh", "io.test" ].join("."),
        [ "Lanyard", "Shared" ].join(" ")
      ).source,
      Regexp::IGNORECASE
    )
    assert_no_match forbidden, File.read(__FILE__)
  end

  test "each item sent is logged with its index and voip.ms's id, never its words" do
    stub_voipms
    logged = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(logged)
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: [ "First item.", "Second item." ])
    lines = logged.string.lines.grep(/voipms sent part/)
    assert_equal [ "voipms sent part 1/2 id=23434", "voipms sent part 2/2 id=23434" ], lines.map(&:strip)
    assert_no_match(/First item|Second item/i, logged.string)
  ensure
    Rails.logger = previous
  end

  # Past GSM-7 one SMS is 70 UCS-2 characters; longer texts go as one MMS.
  test "a text with a character outside GSM-7 is one SMS up to 70, and one MMS past it" do
    forms = stub_voipms
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "🎉" + "a" * 68)
    assert_equal [ [ "sendSMS", "🎉" + "a" * 68 ] ], forms.map { it.values_at("method", "message") }

    forms.clear
    body = "🎉" + "abcd " * 20
    send_now(body)
    assert_equal [ [ "sendMMS", body ] ], forms.map { it.values_at("method", "message") }
  end

  test "an item longer than TEXT_LIMIT in a multi-item send is refused before anything goes" do
    forms = stub_voipms
    oversized = "#{"word " * 409}aaaa"

    error = assert_raises(DurableAssistants::Voipms::Error) { send_now([ "First item.", oversized ]) }
    assert_equal :too_long, error.reason
    assert_match "too long for a text", error.message
    assert_empty forms
  end

  test "a text with a long link past 160 goes whole as one MMS" do
    forms = stub_voipms
    link = "https://example.com/#{"a" * 150}"
    body = "Sign in here: #{link} It lasts ten minutes."

    send_now(body)
    assert_equal [ [ "sendMMS", body ] ], forms.map { it.values_at("method", "message") }
  end

  # An answer back voip.ms refuses (a JSON status: nothing went) is sent again.
  test "asked for tries, a refused send is sent again, up to that many" do
    answers = [ { status: "sms_failed" }, { status: "sms_failed" }, { status: "success", sms: 903 } ].each
    forms = stub_voipms { answers.next }
    assert_equal 903, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Tuesday works.", tries: 3)
    assert_equal [ "Tuesday works." ] * 3, forms.map { it["message"] }

    forms = stub_voipms(status: "sms_failed")
    assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Tuesday works.", tries: 3)
    end
    assert_equal 3, forms.size, "three tries in all"
  end

  test "a refused later item in an array is sent again alone; an item voip.ms took never is" do
    answers = [ { status: "success", sms: 901 }, { status: "sms_failed" }, { status: "success", sms: 902 }, { status: "success", sms: 903 } ].each
    forms = stub_voipms { answers.next }
    items = [ "First item.", "Second item.", "Third item." ]

    send_now(items, tries: 3)
    assert_equal [ items[0], items[1], items[1], items[2] ], forms.map { it["message"] }
    assert_equal [ DurableAssistants::Voipms::PART_GAP ] * 3, @voipms_pauses
  end

  test "a send that may have gone, or failed on voip.ms's side, is never sent again, whatever the tries" do
    forms = stub_voipms { raise Net::ReadTimeout if it["method"] == "sendSMS"; { status: "no_sms" } }
    assert_raises(DurableAssistants::Voipms::Unconfirmed) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Tuesday works.", tries: 3)
    end
    assert_equal 1, forms.count { it["method"] == "sendSMS" }

    WebMock.reset!
    write = stub_request(:post, /voip\.ms/).to_return(status: 503, body: { status: "sms_failed" }.to_json)
    assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Tuesday works.", tries: 3)
    end
    assert_requested write, times: 1
  end

  test "a recognised JSON refusal exposes only its status and the HTTP code" do
    stub_voipms(status: "invalid_credentials", reason: "synthetic-api-password")
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi") }
    assert_equal "voip.ms refused the request (HTTP 200; invalid_credentials)", error.message
  end

  { "a short text" => [ "Fixture text", "sendSMS" ], "a long MMS" => [ "word " * 40, "sendMMS" ] }.each do |kind, (text, method_name)|
    test "an HTTP 200 IP denial for #{kind} refuses after one request" do
      with_local_voipms({ status: "ip_not_enabled", detail: "private_provider_payload" },
        { status: "success", sms: 23434 }) do |requests|
        error = assert_raises(DurableAssistants::Voipms::Error) do
          DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: text) { }
        end
        assert_equal [ :refused, 200, "ip_not_enabled" ], [ error.reason, error.http_code, error.status ]
        assert_not error.outcome_unknown?
        assert_nil error.cause
        assert_no_match(/private_provider_payload/, error.full_message)
        assert_equal [ "POST /api/v1/rest.php HTTP/1.1\r\n" ], requests.map(&:second)
        assert_includes requests.sole.last, %(name="method"\r\n\r\n#{method_name}\r\n)
      end
    end
  end

  test "an IP refusal on a readback can succeed on a fresh connection with the same request" do
    with_local_voipms({ status: "ip_not_enabled" }, { status: "success", sms: [ sms(id: 23434, message: "Fixture text") ] }) do |requests|
      assert_equal 23434, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "Fixture text", since: 1.minute.ago)
      assert_equal 2, requests.size
      assert_equal 2, requests.map(&:first).uniq.size
      assert_equal [ "POST /api/v1/rest.php HTTP/1.1\r\n" ], requests.map(&:second).uniq
      assert_equal 1, requests.map(&:last).uniq.size, "retries post the same multipart body"
    end
  end

  test "three IP refusals exhaust the unchanged readback retry limit" do
    with_local_voipms(*Array.new(3, { status: "ip_not_enabled" })) do |requests|
      error = assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "Fixture text", since: 1.minute.ago)
      end
      assert_equal "ip_not_enabled", error.status
      assert_not error.outcome_unknown?
      assert_equal 3, requests.size
      assert_equal 3, requests.map(&:first).uniq.size
      assert_equal 1, requests.map(&:last).uniq.size
    end
  end

  test "an IP status in a 5xx never resends or reads back" do
    write = stub_request(:post, /voip\.ms/).to_return(status: 503, body: { status: "ip_not_enabled" }.to_json)
    error = assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Fixture text")
    end
    assert_equal :server_error, error.reason
    assert_requested write, times: 1
  end

  test "status lookalikes and other refusals do not retry" do
    [ { status: "not_ip_not_enabled" }, { status: "invalid_credentials", detail: "ip_not_enabled" } ].each do |answer|
      forms = stub_voipms(answer)
      assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Fixture text")
      end
      assert_equal [ "sendSMS" ], forms.map { it.fetch("method") }
    end
  end

  test "malformed and ambiguous IP status bodies reach unknown send handling, not resend" do
    [ '"ip_not_enabled"', '{"status":"ip_not_enabled"', '{"status":"success","status":"ip_not_enabled"}' ].each do |body|
      write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_return(body:)
      read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: '{"status":"no_sms"}')

      assert_raises(DurableAssistants::Voipms::Unconfirmed) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Fixture text")
      end
      assert_requested write, times: 1
      assert_requested read, times: 1
      WebMock.reset!
    end
  end

  test "a status outside the pattern is not echoed, even if the client lists it" do
    [ "synthetic-api-password", "e911_disabled", "rtp_timeout_greater_than_rtp_hold_timeout", 123 ].each do |status|
      stub_voipms(status:)
      error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi") }
      assert_equal "voip.ms refused the request (HTTP 200; unrecognised status)", error.message
    end
  end

  test "a lowercase secret-shaped status not in the list is not echoed" do
    stub_voipms(status: "synthetic_api_password")
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi") }
    assert_equal "voip.ms refused the request (HTTP 200; unrecognised status)", error.message
  end

  test "an unreadable HTTP 200 is unconfirmed after one readback" do
    write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }
      .to_return(body: "<soap:Fault>private_provider_payload</soap:Fault>")
    read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: '{"status":"no_sms"}')

    error = assert_raises(DurableAssistants::Voipms::Unconfirmed) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "private_text_payload")
    end
    assert_equal "Delivery is unknown. Send: unreadable response (HTTP 200; unrecognised status). Readback: no matching text was listed.", error.message
    assert_nil error.cause
    assert_no_match(/private_(provider|text)_payload|synthetic-api-password|4165550199|not sent/i, error.full_message)
    assert_requested write, times: 1
    assert_requested read, times: 1
  end

  # A live case: voip.ms took 17 to 19 seconds to answer a send, past the
  # old 15, and the texts went. Connecting still gives up at 15.
  test "a send waits 45 seconds for voip.ms's answer, and 15 to connect" do
    stub_voipms
    recording_starts do |opened|
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")
      assert_equal [ { open_timeout: 15, read_timeout: 45 } ], opened
    end
  end

  test "a send that times out waiting for the answer is looked up, and found there it was sent, with its id" do
    sent_after_timeout("sendSMS")
    looked_up = answer_lookup("getSMS", [ sms(id: 23999, message: "On my way.") ])

    assert_equal 23999, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")
    assert_equal [ "6475550123", "4165550199", "0" ], looked_up.sole.values_at("did", "contact", "type"), "only the agent's own number, to that recipient, sent"
  end

  test "a long text that times out is looked up via getMMS by its whole body" do
    sent_after_timeout("sendMMS")
    looked_up = answer_lookup("getMMS", [ sms(id: 777, message: TABLE) ])
    assert_equal 777, send_now(TABLE)
    assert_equal 1, looked_up.size
  end

  test "not found, or found only from another number, to another, with other words or from before the send, it is unknown, never failed" do
    sent_after_timeout("sendSMS")
    answer_lookup("getSMS", [ sms(id: 1, message: "On my way.", did: "9055550100"), sms(id: 2, message: "On my way.", contact: "9055550100"),
      sms(id: 3, message: "On my way!"), sms(id: 4, message: "On my way.", date: 1.hour.ago), sms(id: 5, message: "On my way.", type: "1") ])

    error = assert_raises(DurableAssistants::Voipms::Unconfirmed) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.") }
    assert_not_kind_of DurableAssistants::Voipms::Error, error, "not a refusal: it may have gone"
  end

  {
    "refused" => [ { status: "invalid_credentials", detail: "private_lookup_payload" }.to_json, "refused (HTTP 200; invalid_credentials)" ],
    "timed out" => [ Net::OpenTimeout.new("private_lookup_payload"), "timed out opening the connection" ],
    "empty" => [ { status: "no_sms" }.to_json, "no matching text was listed" ]
  }.each do |scenario, (lookup, reason)|
    test "an uncertain send keeps the safe reasons when readback is #{scenario}, without resending" do
      write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout.new("private_send_payload"))
      read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }
      lookup.is_a?(Exception) ? read.to_raise(lookup) : read.to_return(body: lookup)

      error = assert_raises(DurableAssistants::Voipms::Unconfirmed) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "private_send_payload")
      end
      assert_nil error.cause
      assert_no_match(/private_(send|lookup)_payload|6475550123|4165550199|not sent/i, error.full_message)
      assert_requested write, times: 1
      assert_requested read, times: 1
      assert_equal "Delivery is unknown. Send: timed out waiting for a response. Readback: #{reason}.", error.message
    end
  end

  # Asked again later, until it is known (Dispatch#check): nothing listed and
  # a list that can't be had must be told apart, as only the first says it
  # never went.
  test "a later lookup tells nothing listed from a list it couldn't have" do
    answer_lookup("getMMS", [ sms(id: 777, message: "a" * 161) ])
    assert_equal 777, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "a" * 161, since: 1.minute.ago)

    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "no_sms" }.to_json)
    assert_nil DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "Hi", since: 1.minute.ago)

    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_raise(Net::ReadTimeout)
    assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "Hi", since: 1.minute.ago) }
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "invalid_credentials" }.to_json)
    assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: "Hi", since: 1.minute.ago) }
  end

  test "never connecting is plainly not sent, and nothing is looked up" do
    stub_request(:post, /voip\.ms/).to_raise(Net::OpenTimeout)
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi") }
    assert_equal "voip.ms timed out opening the connection; the request was not sent.", error.message
    assert_equal :connect_timeout, error.reason
    assert_not error.outcome_unknown?
    assert_requested :post, /voip\.ms/, times: 1
  end

  test "connection refusal before Net::HTTP yields sends nothing and does not read back" do
    error, starts = recording_starts(failure: Errno::ECONNREFUSED.new("private_connection_payload")) do |started|
      [ assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi")
      end, started ]
    end
    assert_equal :connection_failed, error.reason
    assert_equal Errno::ECONNREFUSED, error.source_class
    assert_not error.outcome_unknown?
    assert_nil error.cause
    assert_no_match(/private_connection_payload/, error.full_message)
    assert_equal [ { open_timeout: 15, read_timeout: 45 } ], starts
    assert_not_requested :any, /voip\.ms/
    assert_equal "Could not reach voip.ms (connection was refused; unrecognised status); the request was not sent.", error.message
    assert_equal "connection was refused (unrecognised status)", error.diagnostic
  end

  test "an unreadable transport response after a send checks the list, never resends" do
    write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }
      .to_raise(Net::HTTPBadResponse.new("private text payload"))
    read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }
      .to_return(body: { status: "no_sms" }.to_json)
    error = assert_raises(DurableAssistants::Voipms::Unconfirmed) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "private text payload")
    end
    assert_nil error.cause
    assert_no_match(/private text payload/, error.full_message)
    assert_requested write, times: 1
    assert_requested read, times: 1
  end

  private
    # voip.ms took the send but its answer never came in time.
    def sent_after_timeout(method)
      stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == method }.to_raise(Net::ReadTimeout)
    end

    def answer_lookup(method, messages)
      key = method.delete_prefix("get").downcase
      forms = []
      stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == method }.to_return do |request|
        forms << voipms_form(request)
        { body: { status: "success", key => messages }.to_json, headers: { "Content-Type" => "application/json" } }
      end
      forms
    end

    # One message as getSMS lists it, its date in UTC as asked (timezone 0).
    def sms(id:, message:, did: "6475550123", contact: "4165550199", type: "0", date: Time.current)
      { id: id.to_s, date: date.utc.strftime("%Y-%m-%d %H:%M:%S"), type: type, did: did, contact: contact, message: message }
    end

  # The API password is the whole account's: no other code may hold it,
  # and only the methods the app needs are reachable.
  test "only the allowed operations can reach voip.ms, and this is the only code that can ask" do
    assert_equal %w[ sendSMS sendMMS getSMS getMMS getDIDsInfo setSMS getVoicemails setVoicemail
                     getRateCentersCAN getDIDsCAN searchDIDsCAN orderDID getBalance setDIDRouting ], DurableAssistants::Voipms::METHODS
    stub_voipms
    %w[ setDIDInfo getVoicemailMessages cancelDID getRecordings setRecording getRecordingFile ].each do |method|
      assert_raises(ArgumentError) { DurableAssistants::Voipms.send(:request, method, account: nil, did: "6475550123") }
    end
    assert_not_requested :any, /voip\.ms/
    assert_raises(NoMethodError) { DurableAssistants::Voipms.request("sendSMS") }

    callers = Dir[Rails.root.join("{app,lib,config,agent}/**/*.{rb,mjs,js,yml,erb}")].reject { it.include?("node_modules") }
      .select { File.read(it).match?(/voip\.ms\/api|api_password|:voipms, :password/) }
    assert_equal [ "config/voipms.yml", "lib/durable_assistants/voipms.rb" ], callers.map { it.delete_prefix("#{Rails.root}/") }.sort
  end

  private
    # A long text with its later parts sent at once, as their jobs would (Agent#text).
    def send_now(body, tries: 1) = DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body:, tries:)

    def own_voip_account
      install_fake_passbolt(name: "Acorn voip.ms", uri: "https://voip.ms")
      agent = create_user.agents.sole
      agent.workspace.update!(voipms_vault_entry: "Acorn voip.ms")
      agent.voipms_account
    end

  public

  test "a 900-character body goes as one sendMMS request, with no pause, returning the mms id" do
    body = ("Long status update for the team. " * 28)[0, 900]
    assert_equal 900, body.length
    forms = stub_voipms(status: "success", mms: 55501)

    assert_equal 55501, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body:)
    assert_equal [ [ "sendMMS", body ] ], forms.map { it.values_at("method", "message") }
    assert_empty @voipms_pauses
  end

  test "a 100-character body goes as one sendSMS request returning the sms id" do
    body = ("Short status update. " * 5)[0, 100]
    assert_equal 100, body.length
    forms = stub_voipms(status: "success", sms: 55502)

    assert_equal 55502, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body:)
    assert_equal [ [ "sendSMS", body ] ], forms.map { it.values_at("method", "message") }
  end

  test "a 2049-character body raises TOO_LONG without sending any request" do
    body = "#{"word " * 409}aaaa"
    assert_equal 2049, body.length
    forms = stub_voipms

    error = assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body:)
    end
    assert_equal :too_long, error.reason
    assert_empty forms
  end

  test "an own-voip account sends 900 chars as sendMMS, 100 chars as sendSMS, and refuses 2049 chars with TOO_LONG" do
    account = own_voip_account
    long_body = ("Own account update. " * 45)[0, 900]
    short_body = ("Own short update. " * 6)[0, 100]
    oversized = "#{"word " * 409}aaaa"

    forms = stub_voipms(status: "success", mms: 55601)
    assert_equal 55601, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: long_body, account:)
    assert_equal [ [ "sendMMS", long_body, "maya", PassboltTestHelper::PASSWORD ] ],
      forms.map { it.values_at("method", "message", "api_username", "api_password") }

    forms = stub_voipms(status: "success", sms: 55602)
    assert_equal 55602, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: short_body, account:)
    assert_equal [ [ "sendSMS", short_body, "maya", PassboltTestHelper::PASSWORD ] ],
      forms.map { it.values_at("method", "message", "api_username", "api_password") }

    forms = stub_voipms
    error = assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: oversized, account:)
    end
    assert_equal :too_long, error.reason
    assert_empty forms
  end

  test "sent_id reads back a 900-character MMS via getMMS on install and own-voip accounts" do
    body = ("Long readback body. " * 45)[0, 900]
    forms = answer_lookup("getMMS", [ sms(id: 779, message: body) ])
    assert_equal 779, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body:, since: 1.minute.ago)
    assert_equal [ "getMMS" ], forms.map { it.fetch("method") }

    account = own_voip_account
    forms = answer_lookup("getMMS", [ sms(id: 780, message: body) ])
    assert_equal 780, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body:, since: 1.minute.ago, account:)
    assert_equal [ [ "getMMS", "maya", PassboltTestHelper::PASSWORD ] ],
      forms.map { it.values_at("method", "api_username", "api_password") }
  end

  test "limit_reached on part 2 raises a refused Error without retrying or sending later parts" do
    with_local_voipms({ status: "success", sms: 901 }, { status: "limit_reached" }, { status: "success", sms: 903 }) do |requests|
      error = assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199",
          body: [ "First part.", "Second part.", "Third part." ], tries: 3)
      end

      assert_equal [ :refused, 200, "limit_reached" ], [ error.reason, error.http_code, error.status ]
      assert error.exhausted?
      assert error.partial?
      assert_equal 1, error.sent_parts
      assert_not error.outcome_unknown?
      assert_includes error.message, "texts can't go until tomorrow"
      assert_equal 2, requests.size, "part 1 once, part 2 once; no retry of limit_reached and no part 3"
      assert_includes requests[0].last, "First part."
      assert_includes requests[1].last, "Second part."
    end
  end

  test "limit_reached on part 1 raises a refused Error at once and sends no part 2" do
    with_local_voipms({ status: "limit_reached" }, { status: "success", sms: 902 }) do |requests|
      error = assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199",
          body: [ "First part.", "Second part." ], tries: 3)
      end

      assert_equal [ :refused, 200, "limit_reached" ], [ error.reason, error.http_code, error.status ]
      assert error.exhausted?
      assert_not error.partial?
      assert_equal 0, error.sent_parts
      assert_not error.outcome_unknown?
      assert_includes error.message, "texts can't go until tomorrow"
      assert_equal 1, requests.size, "no retry and no part 2 after a limit_reached refusal"
      assert_includes requests.sole.last, "First part."
    end
  end

  test "a non-exhausted refusal on part 2 retries up to tries, raises a refused Error, and sends no part 3" do
    with_local_voipms({ status: "success", sms: 901 }, { status: "sms_failed" }, { status: "sms_failed" },
      { status: "sms_failed" }, { status: "success", sms: 903 }) do |requests|
      error = assert_raises(DurableAssistants::Voipms::Error) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199",
          body: [ "First part.", "Second part.", "Third part." ], tries: 3)
      end

      assert_equal [ :refused, 200, "sms_failed" ], [ error.reason, error.http_code, error.status ]
      assert_not error.exhausted?
      assert error.partial?
      assert_equal 1, error.sent_parts
      assert_equal 4, requests.size, "part 1 once, part 2 three tries; no part 3"
      assert_includes requests[0].last, "First part."
      assert requests[1..3].all? { it.last.include?("Second part.") }
    end
  end

  test "an unknown outcome on part 2 still raises Unconfirmed and sends no part 3" do
    with_local_voipms({ status: "success", sms: 901 }, "<soap:Fault/>", { status: "no_sms" }) do |requests|
      assert_raises(DurableAssistants::Voipms::Unconfirmed) do
        DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199",
          body: [ "First part.", "Second part.", "Third part." ], tries: 3)
      end

      assert_equal 3, requests.size, "part 1 send, part 2 unreadable send, part 2 getSMS readback; no part 3"
      assert_includes requests[0].last, "First part."
      assert_includes requests[1].last, "Second part."
      assert_includes requests[2].last, %(name="method"\r\n\r\ngetSMS\r\n)
    end
  end
end
