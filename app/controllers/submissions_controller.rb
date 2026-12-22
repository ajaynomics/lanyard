# A person's message to the agent: words, pictures, other files, or any of
# them. The reply arrives through the sidecar.
class SubmissionsController < ApplicationController
  # A short message from the Watch, with its own token, as JSON.
  allow_watch_access only: :create

  def create
    conversation = @conversation = find_in_workspace(:conversations, params[:conversation_id])
    content = params.fetch(:content, "").to_s
    images = Array(params[:images]).grep(ActionDispatch::Http::UploadedFile)
    files = Array(params[:files]).grep(ActionDispatch::Http::UploadedFile)

    # A non-browser client must not turn a read-only command into a message.
    if content.match?(%r{\A\s*/sweep(?:\s|\z)})
      return refuse_command unless request.format.html? && content.strip == "/sweep" && images.empty? && files.empty?
      return redirect_to conversation_sweep_path(conversation), status: :see_other
    end

    # The person's own words steer (#85) unless they chose Queue: the Watch and
    # a notice's Reply choose nothing.
    busy = params.fetch(:when_busy, "steer")
    raise ActionController::BadRequest unless (content.present? || images.any? || files.any?) && content.bytesize <= 65_536 &&
      Conversation::BUSY_MODES.include?(busy) && Agent::Access.valid_id?(params[:request_id])

    begin
      # Typed in her own signed-in session, not sent by the Watch's token.
      conversation.submit(content, request_id: params[:request_id], when_busy: busy, images: images, files: files, author: Current.user,
        typed: !watch_request?)
    rescue DurableAssistants::PiDurable::Client::Error => error
      # Not answered, or not reached: it goes again by itself under its id (ConversationDeliveryJob), and the page
      # carries on. Not reached includes the old container's 503 not_ready during a deploy (Client::Unavailable). The
      # Watch is told it isn't sent yet; sending again is the same message.
      raise unless error.unanswered? || (error.category.nil? && error.status == 503) || error.is_a?(DurableAssistants::PiDurable::Client::Unavailable)
      submission = conversation.submissions.find_by(request_id: params[:request_id]) or raise
      ConversationDeliveryJob.perform_later(submission)
      raise if request.format.json?
    end
    # A share's pictures went with the message as the composer's own; the staged copies go now.
    Current.user.shares.find_by(id: params[:share_id])&.destroy if params[:share_id].present?
    ahoy.track "Message sent", agent_id: conversation.agent_id, pictures: images.size, files: files.size, when_busy: busy
    sent(conversation)
  rescue Conversation::Submission::TooLarge => refusal
    refuse(conversation, content, images, refusal, status: :unprocessable_entity, error: "too_large")
  rescue Conversation::Submission::Conflict => refusal
    refuse(conversation, content, images, refusal, status: :conflict, error: "conflict")
  rescue Conversation::ImagesRefused, Conversation::FilesRefused => refusal
    refuse(conversation, content, images, refusal, status: :unprocessable_entity, error: "refused")
  rescue Conversation::Submission::Paused => refusal
    refuse(conversation, content, images, refusal, status: :conflict, error: "paused")
  end

  private
    def unreachable_words = @conversation ? Conversation::Failure.said(:unsent, @conversation.agent, super) : super

    def refused_agent = @conversation&.agent

    def sent(conversation)
      respond_to do |format|
        format.turbo_stream { render turbo_stream: submission_streams(conversation) }
        format.html { redirect_to conversation_page_path(conversation), status: :see_other }
        # Accepted by the agent's server under this request id, not yet answered:
        # the same id again is the same message (the sidecar keeps one per id).
        format.json { render json: { conversation_id: conversation.id, request_id: params[:request_id], accepted: true }, status: :accepted }
      end
    end

    def submission_streams(conversation)
      streams = []
      # A connected browser can miss the broadcast during a reconnect. Send
      # the same committed bubble back to the sender if the pull found it.
      # Scope it to this thread in case the response renders after a visit.
      if (message = conversation.messages.find_by(role: "user", request_id: params[:request_id], author: Current.user))
        streams << turbo_stream.append_all("#messages[data-conversation-id='#{conversation.id}']", partial: "messages/message", locals: { message: message })
      end
      # Leave whatever the person has typed since the send alone.
      streams << turbo_stream.replace("composer_request_id", partial: "conversations/request_id")
      streams << turbo_stream.update("composer_error", "")
    end

    # Said in words for the Watch, which shows a refusal's message (SendOutcome).
    def refuse_command
      respond_to do |format|
        format.json { render json: { error: "command", message: "/sweep runs on the thread's page, not as a message." }, status: :unprocessable_entity }
        format.any { head :unprocessable_entity }
      end
    end

    def refuse(conversation, content, images, refusal, status:, error:)
      respond_to do |format|
        # A failed send leaves its request id alone; the echo restores the words and pictures.
        format.turbo_stream { render turbo_stream: turbo_stream.update("composer_error", refusal.message), status: status }
        format.html do
          share = Current.user.shares.new(text: content, submission_request_id: params[:request_id])
          refusals = share.stage(images)
          share.save!
          redirect_to conversation_page_path(conversation, share: share), alert: ([ refusal.message ] + refusals).join(" "), status: :see_other
        end
        format.json { render json: { error: error, message: refusal.message }, status: status }
      end
    end
end
