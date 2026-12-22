# A person answers the agent's question; the answer becomes the call's result.
class Conversations::Invocations::AnswersController < ApplicationController
  include InvocationScoped

  def create
    raise Invocation::Conflict unless @invocation.asks == :question
    answer = params.fetch(:answer, {}).permit(:text, selections: [])
    @invocation.answer!(selections: Array(answer[:selections]).compact_blank, text: answer[:text], by: Current.user)
    if params[:from] == "approvals"
      refresh_or_redirect_to conversation_page_path(@conversation), status: :see_other
    else
      redirect_to conversation_page_path(@conversation), status: :see_other
    end
  rescue ActiveRecord::RecordInvalid => invalid
    destination = params[:from] == "approvals" ? approval_path(@invocation) : conversation_page_path(@conversation)
    redirect_to destination, alert: invalid.record.errors.full_messages.to_sentence, status: :see_other
  end
end
