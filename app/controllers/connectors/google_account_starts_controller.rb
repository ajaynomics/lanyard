class Connectors::GoogleAccountStartsController < ApplicationController
  layout "outside"
  skip_before_action :track_ahoy_visit
  rate_limit to: 10, within: 1.minute

  def create
    no_store
    response.set_header("Referrer-Policy", "no-referrer")
    connector = find_in_workspace(:connectors, params[:connector_id])
    raise ActiveRecord::RecordNotFound if connector.held?
    @agent_bound = params.key?(:agent_id)
    @link = GoogleAccountStart.url(connector, by: Current.user, issued_email: Current.email, expected_email: params[:expected_email],
      agent_id: (params[:agent_id].to_s if @agent_bound))
    status = request.request_parameters["delivery"] == "text" ? text_link(connector) : :created
    render :create, status: status
  rescue GoogleAccountStart::InvalidAddress
    render plain: "Enter the expected Google email address.", status: :unprocessable_content
  rescue GoogleAccountStart::Unavailable => unavailable
    render plain: unavailable.message, status: :service_unavailable
  end

  private
    def text_link(connector)
      unless (to = GoogleAccountStart.text_to(connector, by: Current.user))
        @text_status = "Texting is not available for this link. You can copy it below."
        return :unprocessable_content
      end

      if connector.conversation.agent.text(to:, body: @link).present?
        @text_status = "Text sent to your number on file."
        :created
      else
        text_unconfirmed
      end
    rescue Agent::TextsNotAgreed # her cell's texting box isn't ticked (Agent#text): the link stays to copy
      @text_status = "Texting is not available for this link. You can copy it below."
      :unprocessable_content
    rescue DurableAssistants::Carrier::Error, DurableAssistants::Carrier::Unconfirmed => error
      Rails.error.report(RuntimeError.new("Google start link text failed (#{error.class.name})"), handled: true, context: { mcp_server_id: connector.id })
      text_unconfirmed
    end

    def text_unconfirmed
      @text_status = "We couldn’t confirm the text was sent. Check your phone before trying again."
      :service_unavailable
    end
end
