# A removed or signed-out Google connector's grant, revoked at Google when no
# other sign-in may share it. Google keeps one grant per account and app, so
# revoking it signs out every connector on that account and app. Expected skips
# (:own_other, :shared_account) log at info; errors, and an app that can't be
# read beside another sign-in (:unknown_app), leave the grant in place and
# report via Rails.error (GrantKept). Its sign-in travels encrypted, never in the
# queue in clear text.
class GoogleGrantRevokeJob < ApplicationJob
  Google = DurableAssistants::Google

  class GrantKept < StandardError; end

  def self.seal(connector)
    client = client_of(connector).slice("client_id", "client_secret")
    sign_in = { "id" => connector.id, "user_id" => connector.user_id, "client" => client, "refresh_token" => connector.oauth_tokens["refresh_token"] }
    ActiveRecord::Encryption.encryptor.encrypt(sign_in.to_json)
  end

  def self.client_of(connector)
    McpServer::Authorization.new(connector).client_information.to_h
  rescue McpServer::Unreachable
    {}
  end

  def perform(sealed)
    removed = JSON.parse(ActiveRecord::Encryption.encryptor.decrypt(sealed))
    # Her own other sign-in keeps it only on an app known to be the same; in doubt, :unknown_app below says so.
    return skip(removed, :own_other) if others(removed).any? { it.user_id == removed["user_id"] && known_same_app?(it, removed) }

    # Another person's sign-in on the same account would lose its access with this grant, so whose account each is comes first.
    if others(removed).any?
      # An app that can't be read can't say whose account a sign-in is: the grant stays.
      return report_kept(removed, :unknown_app) if app_id(removed["client"]).blank? || others(removed).any? { app_id(client_of(it)).blank? }
      account = account_of(removed["client"], removed["refresh_token"])
      return skip(removed, :shared_account) if others(removed).any? { account_of_other(it) == account }
    end

    Google.revoke(removed["refresh_token"])
  rescue Google::Error, *Google::MAY_HAVE_GONE, Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, IOError => error
    report_kept(removed, error.class.name)
  end

  private
    # Every other signed-in Google connector that may be on the same app, anyone's, anywhere: one whose app, or the
    # removed one's, can't be read may be.
    def others(removed)
      @others ||= McpServer.where.not(id: removed["id"]).where.not(oauth_tokens: nil).to_a # tenancy-ok: a grant at Google spans workspaces
        .select { it.google && refresh_token(it).present? && same_app?(app_id(client_of(it)), app_id(removed["client"])) }
    end

    def same_app?(one, other) = one.blank? || other.blank? || one == other
    def known_same_app?(connector, removed) = app_id(removed["client"]).present? && app_id(client_of(connector)) == app_id(removed["client"])
    def app_id(client) = client.to_h["client_id"]

    def account_of(client, refresh_token) = Google.subject(Google.refresh(client, refresh_token)["access_token"])
    def account_of_other(connector) = Google.subject(access_token_for(connector))

    def access_token_for(connector)
      tokens = connector.oauth_tokens || {}
      token, expires_at = tokens["access_token"], tokens["expires_at"]
      return token if token.present? && expires_at.present? && Time.zone.at(expires_at.to_i) >= McpServer::RENEW_BEFORE.from_now

      Google.refresh(client_of(connector), refresh_token(connector))["access_token"]
    end

    def client_of(connector) = self.class.client_of(connector)
    def refresh_token(connector) = connector.oauth_tokens&.dig("refresh_token")

    def skip(removed, code) = Rails.logger.info("McpServer #{removed&.dig("id")}: Google grant kept (#{code})")

    def report_kept(removed, code)
      Rails.error.report(GrantKept.new(code.to_s), handled: true, context: { mcp_server_id: removed&.dig("id"), user_id: removed&.dig("user_id") })
    end
end
