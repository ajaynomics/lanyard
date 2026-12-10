# The document as it reads (conversations/documents/_view), for the thread
# asking, which a page showing the canvas fetches when a new version lands
# (Document::Version#show).
class Conversations::Documents::ViewsController < ApplicationController
  include DocumentScoped, Refetched

  def show
    head :not_acceptable unless request.format.turbo_stream?
  end
end
