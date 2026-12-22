require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# Mutant-killing coverage for Agent::IncomingText's STOP, START and HELP keyword handling.
class Agent::IncomingTextKeywordsTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  MOBILE = "6045550199"

  setup do
    @app_name, Rails.application.config.x.app[:name] = Rails.application.config.x.app[:name], "Desk"
    install_sidecar_settings
    install_voipms_settings
    @user = create_user(name: "Member")
    @agent = @user.agents.sole
    @agent.update!(name: "Helper", phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    @forms = stub_voipms
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.application.config.x.app[:name] = @app_name
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "every English opt-out keyword sends the filled English STOP confirmation, and French sends French" do
    with_setting(:app, :name, "Desk") do
      with_setting(:app, :support_address, "desk@help.example.test") do
        expected = Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_STOPPED)
        assert_includes expected, "Desk"
        assert_includes expected, "desk@help.example.test"

        %w[ STOPALL UNSUBSCRIBE CANCEL END REVOKE OPTOUT ].push("OPT OUT").each_with_index do |word, index|
          number = format("21255501%02d", index)
          @forms.clear

          deliver(word, from: number, id: 600 + index)

          assert @agent.reload.texts_stopped?(number), "#{word} opts #{number} out"
          assert_equal [ expected ], sent.map { it["message"] }, "#{word} confirms in filled English"
          assert_empty @submissions
        end

        %w[ ARRET ARRÊT ].each_with_index do |word, index|
          number = format("21255502%02d", index)
          @forms.clear

          deliver(word, from: number, id: 650 + index)

          assert @agent.reload.texts_stopped?(number), "#{word} opts #{number} out"
          assert_equal [ Agent::IncomingText.fill(Agent::IncomingText::FRENCH_STOPPED) ], sent.map { it["message"] }, "#{word} confirms in French"
          assert_empty @submissions
        end
      end
    end
  end

  test "a concurrent START already handled by another worker sends no second confirmation" do
    @agent.stop_texts(MOBILE)
    original = Agent.method(:find_by)
    Agent.define_singleton_method(:find_by) do |*args, **kwargs|
      original.call(*args, **kwargs).tap { Agent.where(id: it.id).update_all(texts_stopped: []) if it }
    end

    deliver("START", id: 702)

    assert_empty sent
    assert_empty @submissions
    assert_not @agent.reload.texts_stopped?(MOBILE)
  ensure
    Agent.define_singleton_method(:find_by, original)
  end

  test "HELP, INFO and AIDE fill app, site, support and agent name for strangers and members" do
    ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current)

    with_setting(:app, :url, "https://a.example.test") do
      with_setting(:app, :support_address, "hi@example.test") do
        %w[ HELP INFO AIDE ].each_with_index do |word, index|
          @forms.clear
          deliver(word, from: "2125550199", id: 710 + index)

          reply = sent.map { it["message"] }.sole
          expected = Agent::IncomingText.fill(Agent::IncomingText::HELPED.fetch(word), name: "Helper")
          assert_equal expected, reply
          assert_includes reply, "Desk"
          assert_includes reply, "hi@example.test"
          assert_includes reply, (word == "AIDE" ? "Helper" : "a.example.test")
        end

        @forms.clear
        deliver("INFO", from: MOBILE, id: 715)
        member_info = sent.map { it["message"] }.sole
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::OWNERS_HELPED), member_info
        assert_includes member_info, "your assistant at a.example.test"

        @forms.clear
        deliver("AIDE", from: MOBILE, id: 716)
        member_aide = sent.map { it["message"] }.sole
        assert_equal Agent::IncomingText.fill(Agent::IncomingText::FRENCH_HELPED, name: "Helper"), member_aide
        assert_includes member_aide, "Helper"
      end
    end
  end

  test "a duplicate HELP claim uses its own savepoint so an outer database transaction stays usable" do
    @agent.received_texts.create!(sms_id: "720")

    ActiveRecord::Base.transaction do
      deliver("HELP", id: 720)
      assert_equal 1, @agent.received_texts.where(sms_id: "720").count
    end

    assert_empty sent
    assert_empty @submissions
  end

  test "a text with a nil body does not crash keyword matching" do
    deliver(nil, id: 730)

    assert_not @agent.reload.texts_stopped?(MOBILE)
    assert_equal 1, @submissions.size
  end

  test "STOP still records the opt-out without calling the carrier when the agent cannot text" do
    remove_voipms_settings

    assert_no_error_reported do
      deliver("STOP", id: 740)
    end

    assert @agent.reload.texts_stopped?(MOBILE)
    assert_empty sent
    assert_empty @submissions
  end

  test "a carrier refusal on a STOP confirmation still opts the number out and reports handled" do
    stub_voipms { { status: "invalid_credentials" } }

    report = assert_error_reported(DurableAssistants::Voipms::Error) do
      deliver("STOP", id: 750)
    end

    assert report.handled
    assert @agent.reload.texts_stopped?(MOBILE)
    assert_empty @submissions
  end

  test "an unconfirmed carrier timeout on a HELP reply does not raise and reports handled" do
    stub_voipms do |form|
      raise Net::ReadTimeout if form["method"] == "sendSMS"
      { status: "no_sms" }
    end

    report = assert_error_reported(DurableAssistants::Voipms::Unconfirmed) do
      deliver("HELP", id: 760)
    end

    assert report.handled
    assert_empty @submissions
  end

  private
    def deliver(body, from: MOBILE, to: @agent.phone_number, id:)
      received = DurableAssistants::Voipms::Received.new(from:, to:, body:, at: Time.current)
      Agent::IncomingText.new(id:, received:).deliver
    end

    def sent = @forms.select { it["method"] == "sendSMS" }
end
