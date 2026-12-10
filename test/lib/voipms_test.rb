require "test_helper"
require_relative "../test_helpers/voipms_test_helper"

class VoipmsTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "a short text goes as SMS, by a multipart POST, with the password in the body and never the URL" do
    forms = stub_voipms
    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")

    assert_requested(:post, "https://voip.ms/api/v1/rest.php", times: 1) { it.uri.query.nil? && it.headers["Content-Type"].start_with?("multipart/form-data; boundary=") }
    assert_equal({ "api_username" => "texts@example.com", "api_password" => "synthetic-api-password", "method" => "sendSMS",
                   "did" => "6475550123", "dst" => "4165550199", "message" => "On my way." }, forms.sole)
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
    assert_equal [ "a" * 70 ], DurableAssistants::Voipms.parts("a" * 70)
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

  test "a 172-character reply goes as standalone SMS of at most 70, split between sentences, unnumbered, back to back, five seconds apart" do
    forms = stub_voipms
    parts = DurableAssistants::Voipms.parts(TABLE)
    assert_equal 172, TABLE.length

    assert_equal [ "Your table for four is booked for 7:30 tonight.", "Ask for the window seat when you arrive, and call the front desk if",
      "the train is late; they hold a table 15 minutes. See you" ], parts
    assert parts.all? { it.length <= 70 }, parts.map(&:length).inspect
    assert parts.none? { it.match?(%r{\A\d+/\d+ }) }, "no 1/2"

    assert_equal 23434, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: TABLE)
    assert_equal parts, texts_in(forms), "every part, in order, from the one call"
    assert_equal [ DurableAssistants::Voipms::PART_GAP ] * 2, @voipms_pauses, "five seconds between parts"
  end

  # Live on a live install: a 10-line reply split at each line went as ten texts, and the phone got three.
  test "a text past one SMS is split between sentences and words, never at a line's end" do
    lines = (1..6).map { "point #{it} about the quote for the Thursday job" }
    parts = DurableAssistants::Voipms.parts(lines.join("\n"))

    assert_operator parts.size, :<, lines.size, "fewer parts than lines"
    assert parts.all? { it.length <= 70 }, parts.map(&:length).inspect
    assert_equal lines.join(" "), parts.join(" ")
  end

  # Her own reply (reply: true): one SMS each part, filled to 160 in GSM-7.
  # Live on a live install: a six-line numbered answer went as seven texts, its numbers stripped.
  NUMBERED = [ "1. Lundi : plombier chez Marc a 9 h, cuisine.", "2. Mardi : devis pour la salle de bain des Roy.",
    "3. Mercredi : facture envoyee a Mme Caron.", "4. Jeudi : rien de prevu, journee libre.",
    "5. Vendredi : livraison du bois vers 14 h.", "6. Samedi : rappeler le client de Laval." ].freeze

  test "her numbered reply goes in the fewest SMS of up to 160, its numbers, lines and order whole, five seconds apart" do
    forms = stub_voipms
    body = NUMBERED.join("\n")
    assert_operator body.length, :>, 160

    DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: body, reply: true)
    assert_equal [ [ "sendSMS", NUMBERED.first(3).join("\n") ], [ "sendSMS", NUMBERED.last(3).join("\n") ] ],
      forms.map { it.values_at("method", "message") }
    assert_equal [ DurableAssistants::Voipms::PART_GAP ], @voipms_pauses
  end

  test "her reply past one SMS is split between lines, keeping each break, then between sentences, never after a list's number" do
    lines = (1..6).map { "point #{it} about the quote for the Thursday job" }
    parts = DurableAssistants::Voipms.parts(lines.join("\n"), reply: true)
    assert_operator parts.size, :<, lines.size, "fewer parts than lines"
    assert_equal lines, parts.flat_map { it.split("\n") }

    assert_equal [ "Your table for four is booked for 7:30 tonight.",
      "Ask for the window seat when you arrive, and call the front desk if the train is late; they hold a table 15 minutes. See you" ],
      DurableAssistants::Voipms.parts(TABLE, reply: true)
    long = "1. " + "word " * 40
    assert DurableAssistants::Voipms.parts(long, reply: true).first.start_with?("1. word"), "the number stays with its line"
  end

  test "her reply's one line past 160, with no sentence end, splits between words: each part one SMS, every word whole and in order" do
    line = (1..45).map { "item#{it}" }.join(" ")
    assert_operator line.length, :>, 160

    parts = DurableAssistants::Voipms.parts(line, reply: true)
    assert_operator parts.size, :>, 1
    assert parts.all? { it.length <= 160 }, parts.map(&:length).inspect
    assert_equal line.split, parts.flat_map(&:split)
    assert_equal (line.length / 160.0).ceil, parts.size, "the fewest parts"
  end

  # A text arrives whole as one text while it fits one SMS: her typographic quotes, dashes and ellipses go as
  # their GSM-7 forms, so they never push a text past one SMS into parts.
  test "a 90-character reply with a curly apostrophe goes as one SMS, the apostrophe straight" do
    forms = stub_voipms
    body = "I’ve booked the dentist for Friday at 10, and moved your call with Sam to Monday morning!!"
    assert_equal 90, body.length

    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body, reply: true)
    assert_equal [ body.tr("’", "'") ], texts_in(forms)
  end

  test "quotes, dashes, an ellipsis and a non-breaking space go as their GSM-7 forms, in one SMS" do
    forms = stub_voipms
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: "‘Yes’ – “maybe” — later on…", reply: true)
    assert_equal [ %('Yes' - "maybe" - later on...) ], texts_in(forms)
  end

  test "a 160-character GSM-7 reply goes as one SMS" do
    forms = stub_voipms
    body = ("Tuesday at 2 works for Sam. " * 6)[0, 160]
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: body, reply: true)
    assert_equal [ body ], texts_in(forms)
  end

  test "the welcome and the STOP and START answers stay one SMS of at most 70 each" do
    texts = [ *Agent::Welcome.constants.flat_map { Array(Agent::Welcome.const_get(it)).grep(String) },
      *Agent::IncomingText::STOPPED.values, *Agent::IncomingText::STARTED ]
    assert texts.any?
    texts.each { assert_equal [ it ], DurableAssistants::Voipms.parts(it), it }
    assert texts.all? { it.length <= DurableAssistants::Voipms::SMS_LIMIT }
  end

  test "each part of a text sent is logged with its number and voip.ms's id, never its words" do
    stub_voipms
    logged = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(logged)
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "15555550100", body: TABLE)
    lines = logged.string.lines.grep(/voipms sent part/)
    assert_equal [ "voipms sent part 1/3 id=23434", "voipms sent part 2/3 id=23434", "voipms sent part 3/3 id=23434" ], lines.map(&:strip)
    assert_no_match(/table/i, logged.string)
  ensure
    Rails.logger = previous
  end

  test "her reply with a character outside GSM-7 keeps parts of up to 70" do
    parts = DurableAssistants::Voipms.parts("🎉" + "abcd " * 20, reply: true)
    assert_operator parts.size, :>, 1
    assert parts.all? { it.encode(Encoding::UTF_16LE).bytesize / 2 <= 70 }, parts.map(&:length).inspect
  end

  test "her reply is found again by its last part as she sent it" do
    body = (NUMBERED + NUMBERED.first(3)).join("\n")
    last = DurableAssistants::Voipms.parts(body, reply: true).last
    answer_lookup("getSMS", [ sms(id: 778, message: last) ])
    assert_equal 778, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: body, since: 1.minute.ago, reply: true)
  end

  # Past GSM-7 one SMS is 70 UCS-2 characters, and a part is at most 70 whatever its alphabet. An emoji has no
  # GSM-7 form; a curly apostrophe has one (PLAIN).
  test "a text with a character outside GSM-7 is one SMS up to 70, and parts of up to 70 past it" do
    forms = stub_voipms
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "🎉" + "a" * 68)
    assert_equal [ "🎉" + "a" * 68 ], forms.map { it["message"] }

    forms.clear
    body = "🎉" + "abcd " * 20
    send_now(body)
    assert_equal %w[ sendSMS sendSMS ], forms.map { it["method"] }
    assert forms.all? { it["message"].encode(Encoding::UTF_16LE).bytesize / 2 <= 70 }, forms.map { it["message"].length }.inspect
    assert_equal body.strip, texts_in(forms).join(" ")
  end

  # voip.ms refuses a part past one SMS (sms_toolong), and a refusal after the first part leaves the text half gone:
  # the line before a link ending at its colon. So every part is checked before any goes.
  test "a word longer than one SMS, a link, is refused before any part goes" do
    forms = stub_voipms
    link = "https://example.com/#{"a" * 150}"

    error = assert_raises(DurableAssistants::Voipms::Error) { send_now("Sign in here: #{link} It lasts ten minutes.") }
    assert_equal :too_long, error.reason
    assert_match "longer than one text", error.message
    assert_empty forms
  end

  test "a link that fits one SMS goes alone and whole" do
    forms = stub_voipms
    link = "https://example.com/#{"a" * 120}"

    send_now("Sign in here: #{link} It lasts ten minutes, so open it soon, before you go out for the evening, please.")
    assert_includes texts_in(forms), link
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

  test "a refused later part is sent again alone; a part voip.ms took never is" do
    answers = [ { status: "success", sms: 901 }, { status: "sms_failed" }, { status: "success", sms: 902 }, { status: "success", sms: 903 } ].each
    forms = stub_voipms { answers.next }
    first, second, third = DurableAssistants::Voipms.parts(TABLE)

    send_now(TABLE, tries: 3)
    assert_equal [ first, second, second, third ], forms.map { it["message"] }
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

  test "a long text is looked up by its last part" do
    body = ("Done: your dentist is now Friday at 10. " * 5).strip
    answer_lookup("getSMS", [ sms(id: 778, message: DurableAssistants::Voipms.parts(body).last) ])
    assert_equal 778, DurableAssistants::Voipms.sent_id(from: "6475550123", to: "4165550199", body: body, since: 1.minute.ago)
  end

  test "a recognised JSON refusal exposes only its status and the HTTP code" do
    stub_voipms(status: "invalid_credentials", reason: "synthetic-api-password")
    error = assert_raises(DurableAssistants::Voipms::Error) { DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi") }
    assert_equal "voip.ms refused the request (HTTP 200; invalid_credentials)", error.message
  end

  { "a short text" => "Fixture text", "a long text's first part" => "word " * 40 }.each do |kind, text|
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
        assert_includes requests.sole.last, %(name="method"\r\n\r\nsendSMS\r\n)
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
    Net::HTTP.singleton_class.prepend(RecordsTimeouts)
    opened = Thread.current[:net_http_timeouts] = []
    DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")
    assert_equal [ { open_timeout: 15, read_timeout: 45 } ], opened
  ensure
    Thread.current[:net_http_timeouts] = nil
  end

  test "a send that times out waiting for the answer is looked up, and found there it was sent, with its id" do
    sent_after_timeout("sendSMS")
    looked_up = answer_lookup("getSMS", [ sms(id: 23999, message: "On my way.") ])

    assert_equal 23999, DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "On my way.")
    assert_equal [ "6475550123", "4165550199", "0" ], looked_up.sole.values_at("did", "contact", "type"), "only the agent's own number, to that recipient, sent"
  end

  test "each part of a long text that times out is looked up by its own words, never as MMS" do
    sent_after_timeout("sendSMS")
    first, second, last = DurableAssistants::Voipms.parts(TABLE)
    looked_up = answer_lookup("getSMS", [ sms(id: 775, message: first), sms(id: 776, message: second), sms(id: 777, message: last) ])
    assert_equal 777, send_now(TABLE), "the last part's id"
    assert_equal 3, looked_up.size
    assert_not_requested(:post, /voip\.ms/) { voipms_form(it)["method"].to_s.end_with?("MMS") }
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
    answer_lookup("getSMS", [ sms(id: 777, message: DurableAssistants::Voipms.parts("a" * 161).last) ])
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
    Net::HTTP.singleton_class.prepend(RecordsTimeouts)
    starts = Thread.current[:net_http_timeouts] = []
    Thread.current[:voip_connection_failure] = Errno::ECONNREFUSED.new("private_connection_payload")

    error = assert_raises(DurableAssistants::Voipms::Error) do
      DurableAssistants::Voipms.send_text(from: "6475550123", to: "4165550199", body: "Hi")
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
  ensure
    Thread.current[:net_http_timeouts] = nil
    Thread.current[:voip_connection_failure] = nil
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

  # What each Net::HTTP.start was asked to wait, while a test listens.
  module RecordsTimeouts
    def start(*arguments, **options, &block)
      Thread.current[:net_http_timeouts]&.push(options.slice(:open_timeout, :read_timeout))
      failure = Thread.current[:voip_connection_failure]
      raise failure if failure
      options[:cert_store] = Thread.current[:voip_test_cert_store] if Thread.current[:voip_test_cert_store]
      super
    end
  end

  private
    def with_local_voipms(*answers)
      key = OpenSSL::PKey::EC.generate("prime256v1")
      certificate = OpenSSL::X509::Certificate.new
      certificate.version, certificate.serial, certificate.public_key = 2, 1, key
      certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
      certificate.not_before, certificate.not_after = 1.minute.ago, 1.minute.from_now
      certificate.sign(key, OpenSSL::Digest.new("SHA256"))
      tls = OpenSSL::SSL::SSLContext.new.tap { it.cert, it.key = certificate, key }
      store = OpenSSL::X509::Store.new.tap { it.add_cert(certificate) }

      Net::HTTP.singleton_class.prepend(RecordsTimeouts)
      Thread.current[:voip_test_cert_store] = store
      TCPServer.open("127.0.0.1", 0) do |listener|
        local = URI("https://localhost:#{listener.local_address.ip_port}/api/v1/rest.php")
        server = OpenSSL::SSL::SSLServer.new(listener, tls)
        requests = []
        worker = Thread.new do
          loop do
            peer = server.accept
            begin
              request_line = peer.gets
              headers = {}
              while (line = peer.gets) && line != "\r\n"
                name, value = line.split(":", 2)
                headers[name.downcase] = value.strip
              end
              requests << [ peer.io.remote_address.ip_port, request_line, peer.read(Integer(headers.fetch("content-length"))) ]
              body = answers.shift&.to_json || '{"status":"unexpected_request"}'
              peer.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
            ensure
              peer.close
            end
          end
        end
        stub_const(DurableAssistants::Voipms, :URL, local) { Timeout.timeout(4) { yield requests } }
      ensure
        worker&.kill&.join
      end
    ensure
      Thread.current[:voip_test_cert_store] = nil
    end

    # voip.ms took the send but its answer never came in time.
    def sent_after_timeout(method)
      stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == method }.to_raise(Net::ReadTimeout)
    end

    def answer_lookup(method, messages)
      forms = []
      stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == method }.to_return do |request|
        forms << voipms_form(request)
        { body: { status: "success", sms: messages }.to_json, headers: { "Content-Type" => "application/json" } }
      end
      forms
    end

    # One message as getSMS lists it, its date in UTC as asked (timezone 0).
    def sms(id:, message:, did: "6475550123", contact: "4165550199", type: "0", date: Time.current)
      { id: id.to_s, date: date.utc.strftime("%Y-%m-%d %H:%M:%S"), type: type, did: did, contact: contact, message: message }
    end

  test "the private transport accepts the exact recording file lookup" do
    forms = stub_voipms
    DurableAssistants::Voipms.send(:request, "getRecordingFile", account: nil, recording: "7")
    assert_equal({ "method" => "getRecordingFile", "recording" => "7" }, forms.sole.except("api_username", "api_password"))
    assert_requested(:post, DurableAssistants::Voipms::URL.to_s, times: 1) { it.uri.query.nil? }
  end

  # The API password is the whole account's: no other code may hold it,
  # and only the methods the app needs are reachable.
  test "only the allowed operations can reach voip.ms, and this is the only code that can ask" do
    assert_equal %w[ sendSMS sendMMS getSMS getMMS getDIDsInfo setSMS getVoicemails setVoicemail getRecordings setRecording getRecordingFile
                     getRateCentersCAN getDIDsCAN searchDIDsCAN orderDID ], DurableAssistants::Voipms::METHODS
    stub_voipms
    %w[ setDIDInfo getVoicemailMessages setDIDRouting cancelDID ].each do |method|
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
end
