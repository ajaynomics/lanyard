# A conversation's screen from the link its agent sent its owner over the
# thread (Tool::ScreenLink): signed for the person signed in, and not yet
# ten minutes old, of a thread of theirs. A live link made for someone else
# says it is the owner's, as a connect link does; any other is not found.
class ScreenLinksController < ApplicationController
  def show
    token = params[:token]
    conversation = Current.user.conversations.find_by(id: Tool::ScreenLink.conversation_id(token, Current.user))
    return redirect_to conversation_screen_path(conversation) if conversation
    owner = Tool::ScreenLink.owner(token)
    return render("connect_links/not_yours", status: :not_found) if owner && owner != Current.user
    raise ActiveRecord::RecordNotFound
  end
end
