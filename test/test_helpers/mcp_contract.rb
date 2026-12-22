# The Streamable HTTP exchange every HTTP connector makes (the 2025 handshake,
# tools/list and tools/call), stated once. The stand-in server answers only a
# request that keeps to it, so the stand-in and the requests the real client
# sends cannot drift apart unseen.
module McpContract
  PROTOCOL = MCP::Configuration::LATEST_HANDSHAKE_PROTOCOL_VERSION
  REQUESTS = %w[ initialize tools/list tools/call ].freeze
  NOTIFICATIONS = %w[ notifications/initialized ].freeze

  # An Exception, not a StandardError, so no rescue on the way back to the test can turn it into a refusal.
  class Breach < Exception; end # rubocop:disable Lint/InheritException

  module_function

  # The request's JSON-RPC message, once it is shown to keep the contract.
  def message!(request)
    message = JSON.parse(request.body)
    breaches = breaches(message, request.headers)
    raise Breach, "#{message['method'].inspect} breaks the MCP contract: #{breaches.to_sentence}" if breaches.any?

    message
  end

  def breaches(message, headers)
    method, params = message.values_at("method", "params")
    [ ("it is not JSON" unless headers["Content-Type"].to_s.start_with?("application/json")),
      ("it does not accept JSON and an event stream" unless %w[ application/json text/event-stream ].all? { headers["Accept"].to_s.include?(it) }),
      ("it is not JSON-RPC 2.0" unless message["jsonrpc"] == "2.0"),
      ("it is no method the contract knows" unless method.in?(REQUESTS + NOTIFICATIONS)),
      ("a request needs an id and a notification has none" unless message.key?("id") == method.in?(REQUESTS)),
      *(initialize_breaches(params) if method == "initialize"),
      ("it does not name the protocol agreed" unless method == "initialize" || headers["Mcp-Protocol-Version"] == PROTOCOL),
      *(call_breaches(params) if method == "tools/call") ].compact
  end

  def initialize_breaches(params)
    [ ("it does not offer the protocol" unless params.to_h["protocolVersion"] == PROTOCOL),
      ("it does not name the client" unless params.to_h.dig("clientInfo", "name").is_a?(String)) ]
  end

  def call_breaches(params)
    [ ("it does not name the tool" unless params.to_h["name"].is_a?(String)),
      ("its arguments are not an object" unless params.to_h["arguments"].is_a?(Hash)) ]
  end

  # The server's side: the answer to a request that keeps the contract, given the tools/call result.
  def answer(message, tools: [], call: nil)
    case message["method"]
    when "initialize" then reply(message, protocolVersion: PROTOCOL, capabilities: { tools: {} }, serverInfo: { name: "stand-in", version: "1" })
    when "notifications/initialized" then { status: 202 }
    when "tools/list" then reply(message, tools: tools)
    when "tools/call" then reply(message, call.call(message["params"]))
    end
  end

  def reply(message, result)
    { status: 200, headers: { "Content-Type" => "application/json" }, body: { jsonrpc: "2.0", id: message["id"], result: result }.to_json }
  end
end
