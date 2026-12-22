module Sidecar
  # A saved sign-in's password, and its account when it has one, for the
  # sidecar to type into the agent's browser once the person has approved the
  # call that asked for it
  # (Tool::SignInWithSavedPassword, Invocation#redeem_sign_in). It answers the
  # sidecar alone, once per approved call, and is never stored or logged here.
  class SignInsController < PrivateController
    def create
      invocation = conversation.invocations.find_by!(task_id: request.request_parameters["taskId"].to_s,
        call_id: request.request_parameters["callId"].to_s)
      data = request.request_parameters
      sign_in = invocation.redeem_sign_in(screen_check: data["screenCheck"], screen_proof: data["screenProof"], screen_target: data["screenTarget"])
      return render json: { error: "sign_in_used" }, status: :gone unless sign_in
      response.set_header("Cache-Control", "no-store")
      if invocation.result["step"] == "security_question"
        render json: { site: sign_in.address, answers: sign_in.answers }
      else
        render json: { site: sign_in.address, sites: sign_in.addresses, host: sign_in.host, username: sign_in.username,
          password: sign_in.password, account: sign_in.account }
      end
    rescue DurableAssistants::Passbolt::Error => error
      Rails.error.report(RuntimeError.new("Sidecar sign-in fetch failed (#{error.class.name})"), handled: true, context: { invocation_id: invocation.id })
      render json: { error: "password_manager", message: error.message }, status: :bad_gateway
    end
  end
end
