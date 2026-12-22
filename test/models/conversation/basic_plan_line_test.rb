require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"
require_relative "../../test_helpers/email_test_helper"

# No unprompted daily send. On the install's lent plan, with no credential of
# her own, her workspace's or her owner's for the model she runs (Agent#on_lent_plan?),
# her first answer of the day to her owner, by text or email, carries the
# plan's line under it (Agent::BasicPlan::NUDGE), added by the app as it goes
# out (Conversation::AnswerBack). Once a day per owner, whatever agent
# answers; never to anyone else, never on the web, and none once her own
# Claude plan, key or gateway is connected.
class Conversation::BasicPlanLineTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActiveJob::TestHelper

  CELL = "6045550199"
  STRANGER = "4165550188"
  WORDS = "Tuesday works."

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @texts = stub_voipms
    @owner = create_user(name: "Robin", email: "robin@example.com")
    @agent = @owner.agents.sole
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true, install_sign_in: true)
    @agent.update_columns(phone_number: "6475550123", model: "anthropic/claude-haiku-5-5")
    ApprovalPhone.create!(user: @owner, agent: @agent, number: CELL, confirmed_at: Time.current)
    @conversation = create_conversation(@agent)
    ActionMailer::Base.deliveries.clear
    # The plan's words name the install and link its Models page.
    @app = Rails.application.config.x.app.slice(:name, :url)
    Rails.application.config.x.app.merge!(name: "Example", url: "http://localhost")
    @entry = 0
  end

  teardown do
    Rails.application.config.x.app.merge!(@app)
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "the line's approved words name the install's plan and link its Models page, which offers a Claude plan and a gateway" do
    assert_equal "I’m running on Example’s plan. You can connect your own Claude plan or gateway any time: http://localhost/workspaces/#{@workspace.id}/credentials",
      line(curly: true)
    assert_equal "I'm running on Example's plan. You can connect your own Claude plan or gateway any time: http://localhost/workspaces/#{@workspace.id}/credentials",
      line(curly: false)
    assert_equal %w[ claude_sub anthropic_key gateway ], Workspaces::CredentialsController::OFFERED
  end

  test "her owner's first text answer of the day carries the line, straight-quoted, as one more text; the second that day doesn't; a day on, it's back" do
    texted_back(1)
    assert_equal [ WORDS, line(curly: false) ], texts_in(@texts)
    assert_no_match(/’/, texts_in(@texts).last)

    @texts.clear
    texted_back(2)
    assert_equal [ WORDS ], texts_in(@texts), "once a day"

    travel Agent::BasicPlan::DAY + 1.minute
    @texts.clear
    texted_back(3)
    assert_equal [ WORDS, line(curly: false) ], texts_in(@texts)
  end

  test "an owner already given the line within the day gets none" do
    @owner.update_columns(plan_nudged_at: 23.hours.ago)

    texted_back(1)
    assert_equal [ WORDS ], texts_in(@texts)
  end

  test "two agents, one owner: only the first answer of the day, from either, carries it" do
    second = @owner.start_agent("Second", workspace: @workspace)
    second.update_columns(phone_number: "6475550124", model: "anthropic/claude-haiku-5-5")

    texted_back(1)
    texted_back(2, conversation: create_conversation(second))
    assert_equal [ WORDS, line(curly: false), WORDS ], texts_in(@texts)
  end

  test "after an answer too long for one SMS, which goes as one MMS, the line still follows as its own last text, whole" do
    # Past one SMS, so the answer goes whole as one MMS; the line would fit beside its end.
    long = "#{Array.new(2) { "Tuesday at ten works, and I will bring the notes from our last visit with me." }.join(" ")} See you then."
    texted_back(1, words: long)

    sent = @texts.select { it["method"].in?(%w[ sendSMS sendMMS ]) }.map { it.values_at("method", "message") }
    assert_equal [ [ "sendMMS", long ], [ "sendSMS", line(curly: false) ] ], sent, "the answer as one MMS, then the line on its own"
  end

  test "her owner's email answer carries the line, curly-quoted, as its last paragraph" do
    perform_enqueued_jobs { emailed_back(1) }

    body = ActionMailer::Base.deliveries.sole.text_part.decoded.strip
    assert body.end_with?("#{WORDS}\n\n#{line(curly: true)}"), body
  end

  test "an answer to anyone but her owner carries no line and leaves her day's line for her" do
    texted_back(1, to: STRANGER)
    perform_enqueued_jobs { emailed_back(2, owners_own: false) }
    assert_nil @owner.reload.plan_nudged_at
    assert_equal [ WORDS ], texts_in(@texts)
    assert_not_includes ActionMailer::Base.deliveries.sole.text_part.decoded, "basic plan"

    texted_back(3)
    assert_equal line(curly: false), texts_in(@texts).last
  end

  test "an answer that never goes, empty or to a number that texted STOP, spends no line; the next that goes carries it" do
    texted_back(1, words: "")
    @agent.update!(texts_stopped: [ CELL ])
    texted_back(2)
    assert_nil @owner.reload.plan_nudged_at
    assert_empty texts_in(@texts)

    @agent.update!(texts_stopped: [])
    texted_back(3)
    assert_equal [ WORDS, line(curly: false) ], texts_in(@texts)
  end

  test "her reply on the web carries no line and spends none" do
    submission = @conversation.submissions.create!(request_id: "web-1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      context: { "owners_own" => true })
    @conversation.messages.create!(role: "user", content: "Plan my week", entry_id: 1, entry_key: "1", request_id: submission.request_id)
    @conversation.messages.create!(role: "assistant", content: WORDS, entry_id: 2, entry_key: "2")

    @conversation.answer_back
    assert_nil @owner.reload.plan_nudged_at
    assert_empty texts_in(@texts)
    assert_empty ActionMailer::Base.deliveries
  end

  test "any reply on the install's lent credential carries it, not only the basic plan's: a team workspace's agent with none of its own" do
    @workspace.update!(self_serve: false, install_sign_in: false)
    @agent.update_columns(model: "anthropic/claude-opus-5-5")
    assert_not @agent.basic_plan?

    texted_back(1)
    assert_equal [ WORDS, line(curly: false) ], texts_in(@texts)
  end

  test "none on what lends no Claude plan: the install's AI gateway for a client workspace, or the stand-in" do
    @workspace.update!(self_serve: false, install_sign_in: false)
    [ "gateway/bedrock/claude-opus-5-5", "local/stand-in" ].each_with_index do |model, i|
      @agent.update_columns(model: model)
      texted_back(i + 1)
    end
    assert_equal [ WORDS, WORDS ], texts_in(@texts)
    assert_nil @owner.reload.plan_nudged_at
  end

  test "it stops once her own Claude plan, key or gateway is connected, her workspace's or her owner's" do
    secrets = { "claude_sub" => { "key" => "sk-ant-oat01-#{"a" * 40}" }, "anthropic_key" => { "key" => "sk-ant-api03-#{"b" * 40}" },
                "gateway" => { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" } }
    id = 0
    [ @workspace, @owner ].each do |holder|
      secrets.each do |kind, secret|
        credential = holder.credentials.create!(kind: kind, name: Credential.named(kind), secret: secret)
        texted_back(id += 1)
        assert_equal [ WORDS ], texts_in(@texts), "#{holder.class.name}'s #{kind}"
        assert_nil @owner.reload.plan_nudged_at, "#{holder.class.name}'s #{kind}"
        credential.destroy!
        @texts.clear
      end
    end

    texted_back(id + 1)
    assert_equal [ WORDS, line(curly: false) ], texts_in(@texts), "removed, she is on the lent plan again"
  end

  private
    def line(curly:) = Agent::BasicPlan.words(Agent::BasicPlan::NUDGE, @workspace, curly:)

    # Her run on a message by text ends in `words`, sent back as it is (AnswerBack#deliver, AnswerBackJob).
    def texted_back(id, to: CELL, words: WORDS, conversation: @conversation)
      submission = conversation.submissions.create!(request_id: "text:#{conversation.agent_id}:#{id}", input_digest: "d",
        payload_digest: "d", definition_digest: "d", answer_back: { "via" => "Text", "to" => to })
      perform_enqueued_jobs(only: AnswerBackJob) do
        Conversation::AnswerBack.new(submission).deliver(reply(conversation, words))
      end
    end

    def emailed_back(id, owners_own: true)
      submission = @conversation.submissions.create!(request_id: "email:#{@agent.id}:#{id}", input_digest: "d", payload_digest: "d",
        definition_digest: "d", answer_back: { "via" => "Email", "to" => @owner.email, "subject" => "Plans" },
        context: { "owners_own" => owners_own })
      Conversation::AnswerBack.new(submission).deliver(reply(@conversation, WORDS))
    end

    def reply(conversation, words)
      @entry += 1
      conversation.messages.create!(role: "assistant", content: words, entry_id: @entry, entry_key: @entry.to_s)
    end
end
