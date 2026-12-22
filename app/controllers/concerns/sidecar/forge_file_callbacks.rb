module Sidecar::ForgeFileCallbacks
  # The sidecar gives up on an upload after this too (agent/forge-files.mjs).
  UPLOAD_WITHIN = 60

  private
    def forge_mode = request.headers["X-Forge-Mode"]

    def forge_session(mode)
      raise ForgeFiles::Invalid if request.query_string.present?
      scope = Agent::Access.resolve(request.headers["X-Forge-Actor"], request.headers["X-Forge-Agent"])
      conversation = scope.agent.conversations.find_by!(durable_id: request.headers["X-Forge-Conversation"])
      invocation = conversation.invocations.find_by!(task_id: request.headers["X-Forge-Task"], call_id: request.headers["X-Forge-Call"])
      ForgeFiles::Binding.check!(invocation)
      [ ForgeFiles::Session.find(invocation, request.headers["X-Forge-Transfer"], mode), invocation ]
    end

    def empty_forge_request!
      raise ForgeFiles::Invalid unless request.get_header("CONTENT_LENGTH").to_s.in?([ "", "0" ]) &&
        request.get_header("HTTP_TRANSFER_ENCODING").blank?
    end

    def forge_download
      raise Agent::Access::Forbidden unless forge_mode == "stage"
      session, = forge_session("stage")
      empty_forge_request!
      file = session.open
      response.set_header("Cache-Control", "no-store")
      response.set_header("Content-Length", session.bytes.to_s)
      response.content_type = "application/octet-stream"
      self.response_body = Stream.new(file)
    rescue Errno::ENOENT
      head :not_found
    rescue ForgeFiles::Invalid
      head :unprocessable_content
    rescue IOError, SystemCallError => error
      Rails.error.report(RuntimeError.new("Forge download failed (#{error.class.name})"), handled: true)
      head :unprocessable_content
    end

    def forge_upload
      raise Agent::Access::Forbidden unless forge_mode.in?(%w[ push-check push ])
      session, invocation = forge_session("push")
      if forge_mode == "push-check"
        empty_forge_request!
        return head :no_content
      end

      length = request.get_header("CONTENT_LENGTH").to_s
      raise ForgeFiles::TooLarge if length.match?(/\A\d{1,20}\z/) && length.to_i > ForgeFiles::MAX_BYTES
      raise ForgeFiles::Invalid unless request.get_header(DurableAssistants::ForgeBody::CONTENT_TYPE) == DurableAssistants::ForgeBody::BINARY &&
        length == session.bytes.to_s

      session.store(request.body_stream, within: UPLOAD_WITHIN) { ForgeFiles::Binding.check!(invocation) }
      head :no_content
    rescue ForgeFiles::TooLarge
      head :content_too_large
    rescue ForgeFiles::Busy
      head :conflict
    rescue ForgeFiles::Invalid
      head :unprocessable_content
    rescue IOError, SystemCallError, Timeout::Error => error
      Rails.error.report(RuntimeError.new("Forge upload failed (#{error.class.name})"), handled: true)
      head :unprocessable_content
    end

    class Stream
      def initialize(file) = @file = file

      def each
        while (chunk = @file.read(ForgeFiles::CHUNK_BYTES))
          yield chunk
        end
      rescue IOError, SystemCallError => error
        Rails.error.report(RuntimeError.new("Forge stream failed (#{error.class.name})"), handled: false)
        raise IOError, "forge_file_transfer_failed", cause: nil
      end

      def close = @file.close
    end
end
