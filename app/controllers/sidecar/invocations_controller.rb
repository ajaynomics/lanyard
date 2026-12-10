module Sidecar
  # Every tool call the sidecar's model makes comes here. The answer is either
  # the call's result ("done") or "waiting" while a person decides; the
  # sidecar holds that wait and asks again when its doorbell rings. With
  # `handBack`, messages wait for the agent: Rails takes an approval's card
  # back ("handedBack") and finishes the call itself (Invocation#hands_back?).
  class InvocationsController < PrivateController
    rescue_from Invocation::Conflict, with: -> { render json: { error: "invocation_conflict" }, status: :conflict }

    def create
      data = request.request_parameters
      # A sidecar from before voice used ordinary chat cannot replay a phone invocation here.
      raise Invocation::Conflict if data.key?("phone")

      screen_sign_in = data.slice("screenCheck", "screenProof", "screenTarget") if data["screenSignIn"] == true
      response.set_header("Cache-Control", "no-store") if screen_sign_in
      render json: Invocation.receive(conversation, task_id: data["taskId"], call_id: data["callId"],
        tool: data["tool"], arguments: data["arguments"], digest: data["digest"], hand_back: data["handBack"] == true, screen_sign_in:)
    end
  end
end
