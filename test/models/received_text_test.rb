require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# One row per text an agent claims, by voip.ms's id: the unique index decides
# which of two workers holding the same text claims it, whatever the timing.
class ReceivedTextTest < ActiveSupport::TestCase
  include AgentTestHelper
  include VoipmsTestHelper

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "the same text claimed twice for one agent is refused by the database" do
    agent = create_user(name: "Robin").agents.sole
    agent.received_texts.create!(sms_id: "700")

    assert_raises(ActiveRecord::RecordNotUnique) { agent.received_texts.create!(sms_id: "700") }
  end

  Words = Data.define(:from, :to, :body)

  # One text a carrier hands over twice under two ids (Agent::IncomingText): the first delivery claims its
  # words for COPY_WINDOW, the other finds them claimed; another agent's, other words, or past the window, not.
  test "the same words from the same number are claimed once within the window, and again after it" do
    robins, kims = %w[ Robin Kim ].map { create_user(name: it).agents.sole }
    words = Words.new(from: "6045550199", to: "6475550123", body: "Running late")

    claim = ReceivedText.claim_words(robins, words)
    assert claim
    assert_nil ReceivedText.claim_words(robins, words), "a copy"
    assert ReceivedText.claim_words(kims, words), "another agent's"
    assert ReceivedText.claim_words(robins, words.with(body: "Running later")), "other words"
    assert ReceivedText.claim_words(robins, words.with(from: "4155550177")), "another number"
    assert_no_match(/Running|6045550199/, robins.received_texts.pluck(:sms_id).join, "kept as a digest only")
    plain = Digest::SHA256.hexdigest([ robins.carrier.name, words.from, words.to, words.body ].to_json)
    assert_not_includes robins.received_texts.pluck(:sms_id).join, plain, "keyed with the app's secret: no guessing whose words they were"

    travel ReceivedText::COPY_WINDOW - 1.second
    assert_nil ReceivedText.claim_words(robins, words), "still within the window"
    travel 2.seconds
    assert ReceivedText.claim_words(robins, words), "a minute on, its own text"
    assert_nil ReceivedText.claim_words(robins, words), "and its copy"
  end

  test "words given back are claimed again at once" do
    robin = create_user(name: "Robin").agents.sole
    words = Words.new(from: "6045550199", to: "6475550123", body: "Running late")

    ReceivedText.claim_words(robin, words).give_back
    assert ReceivedText.claim_words(robin, words)
  end

  # A slow delivery that failed after the window, when another took the words again, gives back only its own.
  test "a claim given back after another delivery took the words again leaves that one's" do
    robin = create_user(name: "Robin").agents.sole
    words = Words.new(from: "6045550199", to: "6475550123", body: "Running late")
    slow = ReceivedText.claim_words(robin, words)
    travel ReceivedText::COPY_WINDOW + 1.second
    assert ReceivedText.claim_words(robin, words)

    slow.give_back
    assert_nil ReceivedText.claim_words(robin, words), "the later one's claim stands"
  end

  test "her own text to the number lets the same words through again; to another number, or the app's keyword answer, not" do
    robin = create_user(name: "Robin").agents.sole
    robin.update!(phone_number: "6475550123")
    words = Words.new(from: "6045550199", to: "6475550123", body: "Yes")
    ReceivedText.claim_words(robin, words)

    ReceivedText.answered(robin, "4155550177")
    assert_nil ReceivedText.claim_words(robin, words), "another number"
    ReceivedText.answered(robin, "+16045550199")
    assert ReceivedText.claim_words(robin, words), "her text to it, its number written either way"
  end

  # Her answer lands between a delivery retaking stale words and reading its claim back. The
  # words are free then, so the delivery claims them anew: a real text is never dropped as a copy.
  test "words answered between retaking them and reading the claim back are claimed anew, not dropped" do
    robin = create_user(name: "Robin").agents.sole
    words = Words.new(from: "6045550199", to: "6475550123", body: "Yes")
    ReceivedText.claim_words(robin, words)
    travel ReceivedText::COPY_WINDOW + 1.second

    answered = false
    retaking = ->(*, payload) do
      next if answered || !payload[:sql].match?(/\AUPDATE "received_texts"/)
      answered = true
      ReceivedText.answered(robin, words.from)
    end
    claim = ActiveSupport::Notifications.subscribed(retaking, "sql.active_record") { ReceivedText.claim_words(robin, words) }

    assert answered, "her answer came between"
    assert claim, "claimed anew"
    assert_equal [ claim.id ], robin.received_texts.ids
    assert_nil ReceivedText.claim_words(robin, words), "and held"
  end

  # A text that never went answers nothing, so a copy of hers still finds its words claimed.
  test "her text that the carrier refused leaves the words claimed" do
    robin = create_user(name: "Robin").agents.sole
    robin.update!(phone_number: "6475550123")
    words = Words.new(from: "6045550199", to: "6475550123", body: "Yes")
    ReceivedText.claim_words(robin, words)
    texted_before(robin, words.from) # its text reached her thread, so her answer needs no consent (Agent::FirstTextConsent)

    forms = stub_voipms(status: "invalid_dst")
    assert_raises(DurableAssistants::Voipms::Error) { robin.text(to: words.from, body: "Shall I book Friday too?") }
    assert_equal [ "sendSMS" ], forms.pluck("method"), "voip.ms was asked, and refused it"
    assert_nil ReceivedText.claim_words(robin, words), "still a copy"
  end

  # Two deliveries both read the same stale claim; only one retakes it, the other is a copy.
  test "of two deliveries that read the same stale claim, one retakes it" do
    robin = create_user(name: "Robin").agents.sole
    words = Words.new(from: "6045550199", to: "6475550123", body: "Running late")
    ReceivedText.claim_words(robin, words)
    travel ReceivedText::COPY_WINDOW + 1.second

    other, stepped_in = nil, false
    read_stale = ->(*, payload) do
      next if stepped_in || !payload[:sql].match?(/\ASELECT .*"received_texts"\."updated_at" </)
      stepped_in = true # before it: the other's own read of the stale claim must not step in again
      other = ReceivedText.claim_words(robin, words)
    end
    claim = ActiveSupport::Notifications.subscribed(read_stale, "sql.active_record") { ReceivedText.claim_words(robin, words) }

    assert other, "the other retook it"
    assert_nil claim, "and this one is a copy"
    assert_equal [ other.id ], robin.received_texts.ids
  end

  # Her text went, so a failure in noting it is reported, never raised to send it again.
  test "her text that went is sent once though noting it as her answer failed" do
    robin = create_user(name: "Robin").agents.sole
    robin.update!(phone_number: "6475550123")
    texted_before(robin, "6045550199") # it texted her first, so her answer needs no consent (Agent::FirstTextConsent)
    forms = stub_voipms
    answered = ReceivedText.method(:answered)
    ReceivedText.define_singleton_method(:answered) { |*| raise ActiveRecord::StatementInvalid, "database is locked" }

    assert_error_reported(ActiveRecord::StatementInvalid) do
      assert_equal 23434, robin.text(to: "6045550199", body: "Shall I book Friday too?"), "voip.ms's id, as when noting it works"
    end
    assert_equal [ "sendSMS" ], forms.pluck("method"), "sent once"
  ensure
    ReceivedText.define_singleton_method(:answered, answered) if answered
  end

  test "the same id at two agents is two texts" do
    robins, kims = %w[ Robin Kim ].map { create_user(name: it).agents.sole }
    robins.received_texts.create!(sms_id: "700")

    assert kims.received_texts.create!(sms_id: "700").persisted?
  end
end
