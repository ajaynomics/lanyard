# A waiting tool call, reached through the signed-in person's conversation. A
# call that is no longer waiting cannot be decided again.
module InvocationScoped
  extend ActiveSupport::Concern

  included do
    before_action :set_invocation
    rescue_from Invocation::Conflict do
      if request.format.json?
        render json: Invocation::Card.new(@invocation.reload, person: Current.user).as_json.merge(error: "answered_or_expired"), status: :conflict
      elsif params[:from] == "approvals"
        flash[:alert] = "That request has already been answered or has expired."
        refresh_or_redirect_to approvals_path, status: :see_other
      else
        redirect_to conversation_page_path(@conversation), alert: "That request has already been answered or has expired.", status: :see_other
      end
    end
  end

  private
    def set_invocation
      @conversation = find_in_workspace(:conversations, params[:conversation_id])
      @invocation = @conversation.invocations.find(params[:invocation_id])
    end
end
