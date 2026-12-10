require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require "turbo/broadcastable/test_helper"

# When the code we texted doesn't arrive, /setup offers another: text it to
# the assistant from the cell given (ApprovalPhone.confirm_by_text). Only that
# person's own pending cell, texting this agent's number, with the code the
# screen shows, confirms it; the assistant's hello answers. Anything else is an
# ordinary text, the number's, never the person's.
class ConfirmByTextTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper, ActionCable::TestHelper, Turbo::Broadcastable::TestHelper

  TOKEN = "t0k3n" * 8
  CELL = "6045550199"
  STRANGER = "6045550142"

  setup do
    install_sidecar_settings
    install_voipms_settings
    Rails.application.config.x.voipms.merge!(sms_token: TOKEN)
    @user = create_user(name: "Robin")
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123")
    create_conversation(@agent)
    @phone = ApprovalPhone.create!(user: @user, agent: @agent, number: CELL, code: "123456", code_sent_at: Time.current, attempts: 0)
    @received = []
    stub_voipms do |form|
      listed = @received.select { it["id"] == form["sms"] }
      form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "the code on the screen, texted from the cell she gave, confirms it, and the hello answers" do
    text "#{@phone.code_to_text}"

    assert @phone.reload.confirmed?
    assert_empty @submissions, "the code is not a message for her thread"
    assert_enqueued_with job: WelcomeJob, args: [ @user, @agent ]
    assert_turbo_stream_broadcasts [ @user, :setup ], count: 1
  end

  # Only a text read back from voip.ms by its id confirms, as only one answers an approval text:
  # a callback's own words could be written by anyone holding a leaked webhook token.
  test "a callback's words for a text voip.ms doesn't list confirm nothing, and go on as an ordinary text" do
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
      get text_webhook_path(TOKEN, id: 777, from: CELL, to: @agent.phone_number, message: @phone.code_to_text)
    end
    assert_equal "ok", response.body

    refute @phone.reload.confirmed?
    assert_equal 0, @phone.attempts, "no try used"
    assert_match(/\A\[Text from #{CELL}\./, words(@submissions.sole["content"]), "an ordinary text, the number's")
  end

  test "the code we texted is typed into the box, never texted back; the screen's code is never typed" do
    refute_equal @phone.code, @phone.code_to_text
    refute @phone.confirm(@phone.code_to_text), "the screen's code typed into the box"
    text @phone.code
    refute @phone.reload.confirmed?, "the texted code texted back"
    assert @phone.confirm(@phone.code)
  end

  test "a wrong code from her cell confirms nothing, and reaches her thread as the number's, not hers" do
    text "000000"

    refute @phone.reload.confirmed?
    assert_no_turbo_stream_broadcasts [ @user, :setup ]
    assert_match(/\A\[Text from #{CELL}\./, words(@submissions.sole["content"]), "not yet hers")
    assert_no_enqueued_jobs only: WelcomeJob
  end

  test "the right code from any other number confirms nothing" do
    text @phone.code_to_text, from: STRANGER

    refute @phone.reload.confirmed?
    assert_match(/\A\[Text from #{STRANGER}\./, words(@submissions.sole["content"]))
  end

  # The same cell may be given by someone else signing up (SignUp#number_a_free_cell).
  test "texting one assistant confirms only its own person's pending cell, never another's holding the same number" do
    other = create_user(name: "Sam")
    other_phone = ApprovalPhone.create!(user: other, agent: other.agents.sole, number: CELL, code: "654321", code_sent_at: Time.current, attempts: 0)

    text other_phone.code_to_text
    refute other_phone.reload.confirmed?, "another person's code, to this assistant"
    refute @phone.reload.confirmed?

    text @phone.code_to_text
    assert @phone.reload.confirmed?
    refute other_phone.reload.confirmed?, "the other person's pending cell is left alone"
  end

  # A new cell given at the same moment (ApprovalPhone.ask) is never confirmed by, nor charged a try for, a text from the old one.
  test "a cell changed between the text's lookup and its lock is neither confirmed nor charged a try" do
    code = @phone.code_to_text
    looked_up = ApprovalPhone.method(:find_by)
    ApprovalPhone.define_singleton_method(:find_by) do |*args, **options|
      looked_up.call(*args, **options).tap { ApprovalPhone.where(id: it.id).update_all(number: STRANGER) if it }
    end
    begin
      text code
    ensure
      ApprovalPhone.singleton_class.remove_method(:find_by)
    end

    @phone.reload
    refute @phone.confirmed?
    assert_equal 0, @phone.attempts, "no try used"
  end

  # The same cell given meanwhile for another of the person's agents is that agent's to confirm, never this text's.
  test "a cell moved to another agent between the text's lookup and its lock is neither confirmed nor charged a try" do
    @user.start_agent("Second assistant")
    other = @user.agents.find_by!(name: "Second assistant")
    code = @phone.code_to_text
    looked_up = ApprovalPhone.method(:find_by)
    ApprovalPhone.define_singleton_method(:find_by) do |*args, **options|
      looked_up.call(*args, **options).tap { ApprovalPhone.where(id: it.id).update_all(agent_id: other.id) if it }
    end
    begin
      text code
    ensure
      ApprovalPhone.singleton_class.remove_method(:find_by)
    end

    @phone.reload
    refute @phone.confirmed?
    assert_equal 0, @phone.attempts, "no try used"
  end

  test "the screen's code keeps the code's limits: three tries, ten minutes" do
    3.times { |n| text "00000#{n}", id: 2000 + n }
    text @phone.code_to_text
    refute @phone.reload.confirmed?, "after three wrong tries"

    @phone.update!(attempts: 0, code_sent_at: 11.minutes.ago)
    text @phone.code_to_text, id: 3000
    refute @phone.reload.confirmed?, "after ten minutes"
  end

  private
    def text(body, from: CELL, to: @agent.phone_number, id: 1000 + @received.size)
      @received << { "id" => id.to_s, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => to, "contact" => from, "message" => body }
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) { get text_webhook_path(TOKEN, id: id) }
      assert_equal "ok", response.body
    end
end
