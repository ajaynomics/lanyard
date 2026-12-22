require "test_helper"
require "net/imap"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# The install stops for a while and starts again with an empty cache, as
# Lanyard did moving to PostgreSQL (GlitchTip 2544), and the catch-all box is
# read, routed and swept as it comes back. Each (agent, Message-ID) reaches the
# sidecar at most once, nothing conflicts, and no sender is told anything:
# (i) old mail below where the box was read to is never taken again, though
#     Action Mailbox let its copy go and the sidecar has it from November,
#     under words of that time;
# (ii) mail whose send the sidecar took as the process stopped, its answer
#     lost, goes again with its original bytes, once, and is taken;
# (iii) new mail to a running agent and a paused one reaches the running
#     agent once, and is held for the paused one with no call to the sidecar;
# (iv) mail Action Mailbox already has, though the box's place never moved
#     past it, is left as it is.
class MailBurstAfterRestartTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include AgentTestHelper, EmailTestHelper

  STOPPED = Time.utc(2026, 12, 16, 13, 31)
  BACK = STOPPED + 17.minutes
  OLD, HALF, SEEN, NEW = %w[ november half seen new ].map { "#{it}@mail.example.test" }

  # The catch-all as Net::IMAP shows it: "n:*" always includes the newest message, even below n.
  class FakeBox
    def initialize(messages) = (@messages = messages)
    def login(_user, _password) = nil
    def examine(_mailbox) = nil
    def responses(name) = yield(name == "UIDVALIDITY" ? [ 7 ] : [])
    def disconnect = nil
    def uid_search(keys) = @messages.keys.select { it >= keys.last.to_i }.presence || [ @messages.keys.max ]
    def uid_fetch(uids, _part) = uids.map { Struct.new(:attr).new({ "UID" => it, "BODY[]" => @messages.fetch(it) }) }
  end

  setup do
    install_sidecar_settings
    install_email_settings
    @original_new = Net::IMAP.method(:new)
    @original_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new

    @owner = create_user(name: "Owner", email: "owner@example.test")
    @runner = @owner.agents.sole
    @sleeper = @owner.personal_workspace.agents.create!(@runner.attributes.slice(*%w[ instructions model ]).merge(user: @owner, name: "Sleeper"))
    Agent.where(id: @runner.id).update_all(email_name: "runner")
    Agent.where(id: @sleeper.id).update_all(email_name: "sleeper", paused_at: STOPPED - 1.hour)
    @runner.reload.conversation.update!(durable_id: "c-run")
    @sleeper.reload.conversation.update!(durable_id: "c-sleep")

    # The sidecar as agent/runtime.mjs#submit keeps it: a request id is admitted once per thread, by its words
    # (requestId, content, whenBusy, author, quietOk; never the definition); the same again is the same
    # send, other words are a conflict.
    @admissions, @admitted, @posts, @conflicts, @answer_lost = {}, [], [], [], false
    # (i) reached the runner in November, before Rails kept a send of its own (Conversation::Submission).
    @admissions[[ "c-run", "email:#{@runner.id}:#{OLD}" ]] = { "content" => "November's words" }
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(body: { models: [], signedIn: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/c-(run|sleep)/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/c-(run|sleep)/submissions\z}).to_return { |request| sidecar_submits(request) }
  end

  teardown do
    Net::IMAP.define_singleton_method(:new, @original_new)
    Rails.cache = @original_cache
    remove_email_settings
    remove_sidecar_settings
  end

  test "a burst of mail after a restart reaches each agent once, holds the paused agent's, and conflicts with nothing" do
    travel_to(STOPPED) do
      open_box(1 => mail(OLD), 2 => mail(HALF))
      CatchAllFetchJob.perform_now
      # (i) Action Mailbox lets its copy go 30 days on (ActionMailbox::IncinerationJob).
      ActionMailbox::InboundEmail.find_by!(message_id: OLD).destroy!
      # (ii) the sidecar takes it as the process stops, and its answer is lost.
      @answer_lost = true
      route(HALF)
      @answer_lost = false
      # (iv) taken in and delivered, the process ending before the box's place moved past it.
      ActionMailbox::InboundEmail.create_and_extract_message_id!(mail(SEEN))
      route(SEEN)
    end
    assert_nil submission(@runner, HALF).accepted_at

    travel_to(BACK) do
      Rails.cache.clear
      open_box(1 => mail(OLD), 2 => mail(HALF), 3 => mail(SEEN), 4 => mail(NEW, to: [ "runner@agents.example", "sleeper@agents.example" ]))
      CatchAllFetchJob.perform_now
      ActionMailbox::InboundEmail.pending.each(&:route)
    end
    travel_to(BACK + 2.minutes) { ConversationRecoveryJob.perform_now }
    travel_to(BACK + 3.minutes) { ConversationRecoveryJob.perform_now }

    assert_empty @conflicts, "nothing conflicts"
    assert_equal @admitted.uniq, @admitted, "each (agent, Message-ID) is admitted at most once"

    assert_not ActionMailbox::InboundEmail.exists?(message_id: OLD), "(i) never taken from the box again"
    assert_empty posts_for(@runner, OLD)
    assert_nil @runner.conversation.submissions.find_by(request_id: "email:#{@runner.id}:#{OLD}")

    half = posts_for(@runner, HALF)
    assert_equal 2, half.size, "(ii) sent again once, by the sweep"
    assert_equal half.first, half.last, "(ii) with its original bytes"
    assert submission(@runner, HALF).accepted_at

    assert_equal 1, posts_for(@runner, NEW).size, "(iii) the running agent's copy goes once"
    assert submission(@runner, NEW).accepted_at
    held = submission(@sleeper, NEW)
    assert held.held?, "(iii) the paused agent's copy is held in Rails"
    assert_nil held.accepted_at
    assert_empty @posts.select { |(thread, _), _| thread == "c-sleep" }, "(iii) and never reaches the sidecar"

    assert_equal 1, ActionMailbox::InboundEmail.where(message_id: SEEN).count, "(iv) not taken into Action Mailbox again"
    assert_equal 1, posts_for(@runner, SEEN).size, "(iv) sent only when it first came"

    sends = Conversation::Submission.where(conversation: [ @runner.conversation, @sleeper.conversation ])
    assert_empty sends.where.not(given_up_at: nil), "nothing given up"
    assert_empty sends.where.not(answered_back_at: nil), "no sender told anything"
    assert_equal %w[ delivered ], ActionMailbox::InboundEmail.distinct.pluck(:status)
  end

  private
    def open_box(messages)
      box = FakeBox.new(messages)
      Net::IMAP.define_singleton_method(:new) { |*, **| box }
    end

    def mail(message_id, to: [ "runner@agents.example" ])
      Mail.new(from: @owner.email, to: to, subject: message_id, body: "About #{message_id}", message_id: "<#{message_id}>",
        date: Time.utc(2026, 12, 16, 13, 0)).to_s
    end

    def route(message_id) = ActionMailbox::InboundEmail.find_by!(message_id: message_id).route

    def submission(agent, message_id) = agent.conversation.submissions.find_by!(request_id: "email:#{agent.id}:#{message_id}")

    def posts_for(agent, message_id) = @posts.select { |(_, request_id), _| request_id == "email:#{agent.id}:#{message_id}" }.map(&:last)

    def sidecar_submits(request)
      body = JSON.parse(request.body)
      key = [ request.uri.path[%r{/conversations/([^/]+)/}, 1], body["requestId"] ]
      words = body.slice("requestId", "content", "whenBusy", "author", "quietOk")
      @posts << [ key, body.except("definition") ]
      known = @admissions[key]
      if known && known != words
        @conflicts << key
        return { status: 409, body: { error: "request_conflict" }.to_json }
      end
      @admitted << key unless known
      @admissions[key] = words
      return { status: 503, body: { error: "agent_unavailable" }.to_json } if @answer_lost
      { status: 202, body: { id: @admissions.keys.index(key) + 1, status: "done" }.to_json }
    end
end
