class Agent::VoiceCall < ApplicationRecord
  belongs_to :agent
  belongs_to :pending_report_workspace, class_name: "Workspace", optional: true
  has_one :post_call_report, class_name: "Agent::VoiceCall::Report", inverse_of: :voice_call

  # Keep the old column in the database for a rolling rollback. It is no
  # longer an authority; an old reader sees new calls as strangers.
  self.ignored_columns += %w[ reach ]
  attr_readonly :caller_assertion_digest, :matched_workspace_id, :matched_membership_id

  def self.record_offer(agent, offer, calling_numbers:, caller_assertion_digest:)
    delivery_id, event_id, session_id, body_digest = offer.values_at(:delivery_id, :event_id, :session_id, :body_digest)
    retried = false
    # SQLite's immediate transaction claims the nonce and session together. PostgreSQL lets a second
    # delivery of the same offer read "no call yet" before the first commits; the unique indexes
    # refuse its write, and it reads again once, finding the first's row: a replay.
    begin
      caller = nil
      status = transaction do
        matches = where(delivery_id:).or(where(event_id:)).or(where(session_id:)).to_a
        if matches.empty?
          assertion = assertion_stage(caller_assertion_digest)
          agent.reload if assertion == :verified
          caller = Caller.resolve(agent.workspace, calling_numbers, assertion:)
          nonce = caller_assertion_digest if assertion == :verified
          agent.voice_calls.create!(offer.merge(caller.references, caller_assertion_digest: nonce))
        elsif matches.any? { |receipt| receipt.body_digest != body_digest }
          next :conflict
        elsif matches.none? { |receipt| receipt.delivery_id == delivery_id }
          # Claim the fresh delivery ID without attaching it to another agent.
          insert!({ delivery_id:, body_digest: })
        end
        :ok
      end
    rescue ActiveRecord::RecordNotUnique
      raise if retried
      retried = true
      retry
    end
    [ status, caller&.stage || :replayed_offer ]
  end

  def self.assertion_stage(digest)
    return :unverified if digest.blank?

    exists?(caller_assertion_digest: digest) ? :replayed_nonce : :verified
  end
  private_class_method :assertion_stage

  # Claimed before OpenAI is asked, so a replay or a second run never asks
  # twice; an answer that may have reached OpenAI stays "unknown".
  # Only the confirmed accept's winner collects the call, with or without a
  # relay. A later job can only requeue a report the winner already captured.
  def answer(config)
    unless self.class.where(id:, outcome: nil).update_all(outcome: "answering", updated_at: Time.current) == 1
      recover_report
      return
    end

    if (parameters = answer_parameters(config))
      report_scope = parameters.delete(:report_scope)
      DurableAssistants::Live.accept(config.api_key, session_id, caller_verified: report_scope.fetch(:matched_at_answer), **parameters)
      report = transaction do
        update!(outcome: "accepted", pending_report_workspace: nil)
        create_post_call_report!(report_scope)
      end
      length = parameters.fetch(:opening).summary_length
      Rails.logger.info("opening_summary_sent=#{length.positive? ? 'yes' : 'no'} opening_summary_length=#{length}")
      if parameters[:delegation]
        ending = EndCall.new(self, report:, key: config.api_key) if parameters.dig(:delegation, :responses, :tools).include?(EndCall::TOOL)
        relay = Relay.new(self, report:, ending:)
      end
      listen(config, report:, relay:)
    else
      DurableAssistants::Live.reject(config.api_key, session_id)
      update!(outcome: "rejected")
      nil
    end
  rescue DurableAssistants::Live::Error => error
    if error.is_a?(DurableAssistants::Live::Unknown)
      update!(outcome: "unknown")
    else
      update!(outcome: "failed", pending_report_workspace: nil)
    end
    raise
  end

  def relay_member(report = post_call_report)
    member = Caller.current(self).member
    return unless member && outcome == "accepted" && !agent.paused_at && report&.matched_at_answer? &&
      report.voice_call_id == id && report.workspace_id == agent.workspace_id && report.actor_id == agent.user_id

    member
  end

  VIA = "Phone call".freeze
  # The caller's number is never kept, so the thread names no one.
  FROM = "your phone line's caller".freeze

  private
    def recover_report
      report = post_call_report
      VoiceCallReportJob.perform_later(report) if report&.captured_at && !report.posted_at
    end

    # The encrypted report takes the call's words when its own stream ends.
    def listen(config, report:, relay:)
      return unless agent

      transcript, lost = Transcript.new, nil
      begin
        stream = DurableAssistants::Live.attach(config.api_key, session_id, call_id: id) do |event, sideband|
          transcript << event
          if relay
            relay.handle(event, sideband)
          elsif DurableAssistants::Live.function_call(event)
            Rails.logger.info("Voice relay stage=not_offered")
          end
        end
        lost = stream == :reattached
      rescue DurableAssistants::Live::Error => error
        Rails.error.report(error, handled: true, context: { voice_call_id: id })
        lost = true
      end

      words = transcript.lines(agent.name).presence
      report.capture(words, incomplete: lost || !transcript.closed)
      VoiceCallReportJob.perform_later(report)
      Rails.logger.info("Voice call #{id} transcript captured=#{words ? 'yes' : 'no'} incomplete=#{report.incomplete? ? 'yes' : 'no'}").tap do
        relay&.flush_diagnostics
      end
    end

    def answer_parameters(config)
      agent&.with_lock do
        # A gateway-confined or gateway-backed assistant's words go only to its AI gateway, never to the voice model (AiGateway).
        if AiGateway.blocks_openai_voice?(agent)
          Rails.logger.warn("Voice call rejected: a client workspace's agent uses only the AI gateway")
          next
        end
        caller = Caller.current(self)
        backend = config.backend_model.presence if caller.verified?
        delegation = Relay.delegation(backend, end_call: EndCall.enabled_for?(agent.id, config)) if backend
        prompt = Agent::VoicePrompt.new(agent, caller:, delegation:)
        # A move can leave this workspace empty while the provider is answering.
        update!(pending_report_workspace_id: agent.workspace_id)
        { model: config.model, instructions: prompt.to_s, opening: prompt.opening, delegation:,
          report_scope: { workspace_id: pending_report_workspace_id, actor_id: agent.user_id, matched_at_answer: caller.verified? } }
      end
    rescue ActiveRecord::RecordNotFound
      nil
    end
end
