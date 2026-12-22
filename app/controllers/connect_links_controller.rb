# The link an agent sends her owner (Tool::LinkToConnect): a token for her and
# one service, opened by her workspace's owner, signed in. A service opens on
# the chat's one Connect button, which comes back to her thread; a computer,
# on her computer's settings. Anyone else signed in is told whose link it is
# and whom they are signed in as, and nothing of her; a link that lapsed, or
# was signed for another service, finds nothing but how to get a new one.
class ConnectLinksController < ApplicationController
  def show
    @service = params[:service]
    @agent = Tool::LinkToConnect.agent(params[:token], @service)
    # A link opens until its service is connected, however long it was made to last.
    return render(:expired, status: :not_found) unless @agent && !connected?
    return render(:not_yours, status: :not_found) unless @agent.owned_by?(Current.user)
    return redirect_to(@agent.workspace.self_serve? ? agent_page_path(@agent) : agent_section_path(@agent, :computer)) if @service == Tool::LinkToConnect::COMPUTER

    @entry = DurableAssistants.config(:connectors, :gallery, @service.to_sym) or raise ActiveRecord::RecordNotFound
  end

  private
    # As the tool refuses a link for one (Tool::LinkToConnect#refusal).
    def connected? = Tool::LinkToConnect.connected?(@agent, @service)
end
