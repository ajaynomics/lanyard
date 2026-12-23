module Sidecar
  # The sidecar asks before it admits or runs anything for a scope, before
  # every tool call and model request too. The answer names exactly the scope
  # asked about; anything else is refused. A paused agent is refused, so a
  # turn under way stops at its next step and spends nothing (Agent::Pausable).
  class AccessesController < PrivateController
    def create
      scope = access
      return render json: { allowed: false, paused: true } if scope.agent.paused?
      # Every model request and tool call asks here, whatever started the run.
      return render json: { allowed: false } if scope.agent.workspace.over_monthly_ceiling?
      # A model request says whether it goes to the AI gateway, and each workspace keeps to its side (AiGateway).
      # Every other check says it is none (`tool`); one that says neither is a model request a client workspace refuses.
      if (refused = AiGateway.refusal(scope.agent.workspace, gateway: params[:gateway] == true,
          model: (requested_model(scope) if params.key?(:gateway)))) && (params.key?(:gateway) || params[:tool] != true)
        return render json: { allowed: false, refused: refused }
      end
      # A model request with nothing to think on: a model the install's plan doesn't run, with
      # no plan of her own for it, whatever started the run (a held message, /compact, a
      # helper, a retry, a turn already going). Asked of the model the request names, which
      # its credential is picked for below.
      return render json: { allowed: false } if params.key?(:gateway) && !scope.agent.can_think?(requested_model(scope))
      permission = { allowed: true, actorId: scope.actor_id, workspaceId: scope.workspace_id, cwd: scope.cwd }
      # A model request runs on the agent's own sign-in or key for the model it names when it has one, never the install's.
      if params.key?(:gateway) && (credential = scope.agent.thinking_credential_for(requested_model(scope)))
        gateway_model = credential.gateway_route_for(requested_model(scope)) if credential.gateway?
        permission[:modelCredential] = {
          kind: credential.kind, key: credential.key, baseUrl: credential.base_url,
          model: (gateway_model if gateway_model && !Credential::GATEWAY_MODELS.key?(gateway_model))
        }.compact
      end
      if request.request_parameters.key?("voiceProof")
        member = verified_voice_member
        return render json: { allowed: false } unless member

        permission[:voiceVerified] = true
        if request.content_mime_type == Mime[:json] && request.request_parameters["voiceSpeaker"] == true
          permission[:voiceSpeaker] = { name: voice_speaker_name(member.user), role: member.owner? ? "owner" : "member" }
        end
        return render json: permission
      end

      computer = scope.agent.computer
      permission[:sshScreenSelected] = true if params[:browserUse] == true && computer&.guest_screen_selected?
      if params[:configuredSsh] == true && computer&.configured_ssh? && !computer.held? && (target = computer.descriptor)
        permission[:configuredSsh] = target.slice(:host, :user, :folder, :keyring)
      end
      # The retained Sprite stays available to SSH when the guest screen is not selected.
      # keepImage, said either way: unsaid, the sidecar leaves its guest files alone.
      if params[:retainedBrowser] == true && conversation.retained_browser?
        permission[:retainedBrowser] = { prefix: computer.name, conversationId: conversation.durable_id, keepImage: computer.keep_image? }
      end
      if params[:sshScreen] == true && (target = conversation.ssh_screen_for(scope.agent.user))
        permission[:sshScreen] = target
      end
      # Its agent's own SSH computer's browser relay, granted afresh for each call (Computer#browser_relay).
      if params[:browserRelay] == true && (relay = computer&.browser_relay)
        permission[:browserRelay] = relay.merge(conversationId: conversation.durable_id)
      end
      if params[:sandboxBrowser] == true && (name = scope.agent.sandbox_drive_browser)
        permission[:sandboxBrowser] = { name: name, conversationId: conversation.durable_id,
                                         ssh: computer.descriptor.slice(:host, :user, :folder, :keyring) }
      end
      render json: permission
    end

    private
      # The model a request asks for, as both the gate and the credential pick read it:
      # the name it gives, else the one its agent runs, so neither asks of one model and picks for another.
      def requested_model(scope)
        model = params[:model]
        model.is_a?(String) && model.present? ? model : scope.agent.running_model
      end

      def verified_voice_member
        proof = request.request_parameters["voiceProof"]
        return unless proof.is_a?(Hash) && proof.keys.sort == %w[ membershipId submissionDigest submissionId ]
        return unless proof["submissionId"].is_a?(String) && proof["submissionId"].match?(/\A[1-9][0-9]{0,18}\z/) &&
          proof["membershipId"].is_a?(String) && proof["membershipId"].match?(/\A[1-9][0-9]{0,18}\z/) &&
          proof["submissionDigest"].is_a?(String) && proof["submissionDigest"].match?(/\A[a-f0-9]{64}\z/)

        ActiveRecord::Base.logger.silence do
          conversation.submissions.find_by(id: proof["submissionId"])&.verified_voice_member(proof)
        end
      end

      def voice_speaker_name(user)
        name = user.name
        return unless name&.valid_encoding? && user.named?
        name if name.length <= User::NAME_LIMIT && !name.match?(/[\p{N}\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
      end
  end
end
