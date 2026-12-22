# The person saves the sign-in an agent asked for (Tool::AskForSignIn). The
# password goes from this request to the password manager and nowhere else:
# not the database, the call's result, the page or the log.
class Conversations::Invocations::SignInsController < ApplicationController
  include InvocationScoped

  def create
    # Checked before anything reaches the vault; approve! checks the kind again.
    raise Invocation::Conflict unless @invocation.answerable? && @invocation.asks == :sign_in
    fields = params.expect(sign_in: %i[ username password ])
    return redirect_to(return_path, alert: "Type the username and password.", status: :see_other) if fields.values_at(:username, :password).any?(&:blank?)

    name = @invocation.arguments["name"].to_s
    if @invocation.agent.reserved_sign_in?(name)
      raise DurableAssistants::Passbolt::Error.new(
        Tool::AskForSignIn::RESERVED,
        report_context: { operation: "update", reason: "reserved_name" }
      )
    end
    matches = DurableAssistants::Passbolt.sign_ins(@invocation.agent, report: false).select { it.name.casecmp?(name) }
    if matches.many?
      raise DurableAssistants::Passbolt::Error.new(
        "More than one item is called #{name}. Use a unique saved sign-in name.",
        report_context: { operation: "update", reason: "ambiguous_name" }
      )
    elsif matches.one?
      DurableAssistants::Passbolt.update(@invocation.agent, matches.first.id,
        username: fields[:username], password: fields[:password])
    else
      DurableAssistants::Passbolt.save(@invocation.agent, name: name, address: @invocation.arguments["site"],
        username: fields[:username], password: fields[:password], report: false)
    end
    @invocation.approve!(by: Current.user, kind: :sign_in)
    notice = "Saved. #{@invocation.agent} can use it now."
    if params[:from] == "approvals"
      flash[:notice] = notice
      refresh_or_redirect_to approvals_path, status: :see_other
    else
      redirect_to conversation_page_path(@conversation), notice: notice, status: :see_other
    end
  rescue DurableAssistants::Passbolt::Error => error
    Rails.error.report(RuntimeError.new("Sign-in approval save failed (#{error.class.name})"), handled: true,
      context: { invocation_id: @invocation.id }.merge(error.report_context || {}))
    redirect_to return_path, alert: error.message, status: :see_other
  end

  private
    def return_path
      params[:from] == "approvals" ? approval_path(@invocation) : conversation_page_path(@conversation)
    end
end
