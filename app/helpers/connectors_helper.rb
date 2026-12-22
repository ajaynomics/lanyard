# Connector presentation helpers (status, title, logo, naming).
module ConnectorsHelper
  # A connector's status (McpServer#status) as a word and a colour.
  CONNECTOR_STATUSES = {
    "ok" => [ "Connected", "connected" ],
    "needs_sign_in" => [ "Needs sign-in", "attention" ],
    "failing" => [ "Error", "error" ],
    "off" => [ "Off", "off" ],
    "listing" => [ "Listing tools…", "off" ],
    "no_computer" => [ "No computer", "attention" ],
    "unavailable" => [ "Unavailable", "off" ]
  }.freeze

  # Why a held connector is off (McpServer::Held).
  def held_reason(connector) = "Off since #{connector.user} left #{connector.workspace}"

  def connector_status(connector, conversation = nil)
    word, kind = CONNECTOR_STATUSES.fetch(connector.status(conversation))
    render "ui/status", text: word, kind: kind
  end

  # A connector added from the gallery shows as its service, with its own
  # name beside when that is not the service's: "Gmail · gmail_work".
  def connector_title(connector)
    key, entry = connector.gallery
    return connector.name unless entry
    connector.name == key.to_s ? entry[:label] : "#{entry[:label]} · #{connector.name}"
  end

  def connector_logo(connector) = connector_tile(connector.gallery&.last&.dig(:label) || connector.name)

  # A name for another account of a gallery service, free among the person's: gmail_2, gmail_3.
  def free_connector_name(key, taken) = (2..).lazy.map { "#{key}_#{it}" }.find { !taken.include?(it) }
end
