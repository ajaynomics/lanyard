# Refreshes an agent computer's idle Sprites onto Computer.current_image by
# rebasing in place through the sidecar without ever recreating or losing /home.
class Computer::SpriteRefresh
  ACTIVE_WINDOW = 10.minutes
  ACTIVE_INVOCATION_STATES = %i[ pending awaiting_person approved running checking_gmail_reply ].freeze
  IMAGE_DIGEST = /@sha256:([a-f0-9]{64})\z/i

  def self.report_unpulled(unpulled)
    count = unpulled[:count].to_i
    return unless count.positive?

    image = unpulled[:image]
    Rails.error.report(
      RuntimeError.new("Sprite target image not pulled: #{image} (#{count} skipped)"),
      handled: true,
      context: { image: image, count: count }
    )
  end

  def initialize(computer, client: DurableAssistants::PiDurable::Client.new, unpulled: nil)
    @computer = computer
    @client = client
    @owns_unpulled = unpulled.nil?
    @unpulled = unpulled || { image: nil, seen: false, count: 0 }
  end

  def call
    if (skip = computer_skip_reason)
      return { status: :skipped, reason: skip, sprites: {} }
    end

    outcomes = computer.agent.conversations.where.not(durable_id: nil).order(:id).each_with_object({}) do |conversation, results|
      results[conversation.id] = refresh_conversation(conversation)
    end
    self.class.report_unpulled(@unpulled) if @owns_unpulled
    { status: :ok, sprites: outcomes }
  end

  private
    attr_reader :computer, :client

    def target_image = Computer.current_image.presence

    def same_image?(left, right)
      left_digest = image_digest(left)
      right_digest = image_digest(right)
      return left_digest == right_digest if left_digest && right_digest

      left == right
    end

    def image_digest(image) = image.to_s[IMAGE_DIGEST, 1]&.downcase

    def computer_skip_reason
      return :not_sprite unless (computer.sprites? && computer.on?) || computer.retains_browser?
      return :no_current_image unless target_image
      return :kept if computer.keep_image?
      :held if computer.held?
    end

    def refresh_conversation(conversation)
      if (skip = conversation_skip_reason(conversation))
        return { status: :skipped, reason: skip }
      end

      info = client.computer(conversation.access, conversation.durable_id, **computer.sidecar_target)
      return { status: :skipped, reason: :recently_active } if platform_recent?(info["lastActiveAt"])

      state = info["state"]
      return { status: :skipped, reason: :missing } if state == "missing"
      return { status: :skipped, reason: :unavailable } unless state.in?(%w[ stopped running ])

      platform_image = info["image"].presence
      current_image = platform_image || conversation.sprite_image.presence
      return { status: :skipped, reason: :unknown_image } if current_image.blank?

      if same_image?(current_image, target_image)
        conversation.record_sprite_image(platform_image) if platform_image
        return { status: :skipped, reason: :already_current }
      end

      rebase(conversation)
    rescue StandardError => error
      Rails.error.report(error, handled: true, severity: :error, context: { computer_id: computer.id, conversation_id: conversation.id })
      { status: :failed, error: error.class.name }
    end

    def conversation_skip_reason(conversation)
      return :live_call if live_call?(conversation)
      return :turn_in_flight if turn_in_flight?(conversation)
      :recently_active if conversation_recent?(conversation)
    end

    def live_call?(conversation)
      inbound = computer.agent.voice_calls.left_joins(:post_call_report)
        .where(outcome: %w[ answering accepted ])
        .where("agent_voice_call_reports.id IS NULL OR agent_voice_call_reports.captured_at IS NULL")
        .exists?
      return true if inbound

      # Check all of the agent's conversations so an active outbound call blocks stopping its Sprite.
      computer.agent.conversations.joins(invocations: :outbound_call).where(outbound_calls: { ended_at: nil }).exists?
    end

    def turn_in_flight?(conversation)
      conversation.live_reply? ||
        conversation.status == "running" ||
        conversation.invocations.where(state: ACTIVE_INVOCATION_STATES).exists? ||
        conversation.submissions.where(accepted_at: nil).exists?
    end

    def conversation_recent?(conversation)
      [ conversation.last_message_at, conversation.replied_at ].compact.any? { it.after?(ACTIVE_WINDOW.ago) }
    end

    def platform_recent?(timestamp)
      return false if timestamp.blank?

      Time.iso8601(timestamp.to_s).after?(ACTIVE_WINDOW.ago)
    rescue ArgumentError => error
      Rails.error.report(error, handled: true, context: { computer_id: computer.id })
      true
    end

    def rebase(conversation)
      return skip_unpulled if @unpulled[:seen]

      held = computer.with_lock do
        next false if computer.held?
        computer.hold!
        true
      end
      return { status: :skipped, reason: :held } unless held

      rebased = nil
      begin
        conversation.reload
        return { status: :skipped, reason: :live_call } if live_call?(conversation)
        return { status: :skipped, reason: :turn_in_flight } if turn_in_flight?(conversation)

        rebased = rebase_with_retry(conversation)
      rescue DurableAssistants::PiDurable::Client::Error => error
        raise unless image_not_pulled?(error)

        return skip_unpulled
      ensure
        computer.release!
      end

      conversation.record_sprite_image(rebased["image"].presence || target_image)
      { status: :rebased }
    end

    def image_not_pulled?(error) = error.status == 409 && error.category == "image_not_pulled"

    def skip_unpulled
      @unpulled[:seen] = true
      @unpulled[:image] ||= target_image
      @unpulled[:count] += 1
      { status: :skipped, reason: :image_not_pulled }
    end

    def rebase_with_retry(conversation)
      retried = false
      begin
        client.rebase_computer(conversation.access, conversation.durable_id, **computer.sidecar_target, image: target_image)
      rescue DurableAssistants::PiDurable::Client::Error => error
        raise if error.unanswered?

        if error.status.nil? || error.status >= 500
          unless retried
            retried = true
            retry
          end
          alert_operators(conversation)
        end
        raise
      end
    end

    def alert_operators(conversation)
      DurableAssistants.config(:alerts, :emails, default: []).each do |to|
        AlertMailer.sprite_rebase_failed(computer, conversation, to: to).deliver_later
      end
    end
end
