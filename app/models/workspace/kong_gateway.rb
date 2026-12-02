# A workspace's own Kong AI Gateway base URL and virtual key. When set, every
# kong/* model call for agents in this workspace routes through this endpoint
# with this virtual key instead of the install's KONG_BASE_URL / KONG_VIRTUAL_KEY.
# Both fields must be set together so a workspace's custom URL can never receive
# the install's shared virtual key.
module Workspace::KongGateway
  extend ActiveSupport::Concern

  included do
    encrypts :kong_virtual_key

    normalizes :kong_base_url, with: -> { it.strip.delete_suffix("/").delete_suffix("/v1").presence }
    normalizes :kong_virtual_key, with: -> { it.strip.presence }

    validates :kong_virtual_key, length: { maximum: 512 },
      format: { with: /\A[\x21-\x7e]+\z/, message: "must contain only printable characters without spaces" },
      allow_nil: true
    validate :kong_gateway_complete
    validate :kong_base_url_safe, if: :kong_base_url?
  end

  def kong_gateway_configured?
    kong_base_url.present? && kong_virtual_key.present?
  end

  def kong_virtual_key_hint
    kong_virtual_key_in_database&.last(4)
  end

  def clear_kong_gateway!
    update!(kong_base_url: nil, kong_virtual_key: nil)
  end

  private
    def kong_gateway_complete
      return unless kong_base_url.present? ^ kong_virtual_key.present?

      errors.add(:kong_base_url, "is required when setting a Kong virtual key") if kong_base_url.blank?
      errors.add(:kong_virtual_key, "is required when setting a Kong base URL") if kong_virtual_key.blank?
    end

    def kong_base_url_safe
      uri = URI.parse(kong_base_url)
      return errors.add(:kong_base_url, "must not include a username or password") if uri.userinfo.present?
      return if uri.is_a?(URI::HTTP) && uri.host.present? && (install_kong_host?(uri.host) || McpServer::InternalHosts.include?(uri))
      return errors.add(:kong_base_url, "must start with https://") unless uri.is_a?(URI::HTTPS) && uri.host.present?

      errors.add(:kong_base_url, "can't be this server or its private network") if McpServer.internal?(uri.host)
    rescue URI::InvalidURIError
      errors.add(:kong_base_url, "is not a web address")
    end

    def install_kong_host?(host)
      install_url = ENV["KONG_BASE_URL"].to_s.strip
      return false if install_url.blank?

      URI.parse(install_url).host&.downcase == host.downcase
    rescue URI::InvalidURIError
      false
    end
end
