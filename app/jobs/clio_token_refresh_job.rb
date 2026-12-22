# Every Monday (config/recurring.yml), deliberately global: each Clio
# connector renews its 30-day access token, so a sign-in nobody has used for
# weeks still works (McpServer::Clio#renew). Clio keeps the refresh token the
# same; renew saves a new one only if Clio sends it. One that
# cannot renew tells the alert list (ALERTS__EMAILS) by its id alone, and the
# rest go on. The failure is logged and reported by class and id only: a vault
# or Clio failure's message is not known to be free of secrets.
class ClioTokenRefreshJob < ApplicationJob
  limits_concurrency key: "clio_token_refresh"

  def perform
    McpServer.not_held.where.not(oauth_tokens: nil).find_each do |connector| # tenancy-ok: the weekly renewal covers every signed-in Clio connector
      next unless connector.clio?
      McpServer::Clio.new(connector).renew
    rescue => failure
      Rails.logger.warn "Clio connector #{connector.id} could not renew (#{failure.class.name})"
      Rails.error.report(RuntimeError.new("Clio connector #{connector.id} could not renew (#{failure.class.name})"), handled: true, context: { mcp_server_id: connector.id })
      DurableAssistants.config(:alerts, :emails, default: []).each { AlertMailer.clio_renewal_failed(connector, to: it).deliver_later }
    end
  end
end
