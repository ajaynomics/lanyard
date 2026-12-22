class McpServer::WikiUpdate
  # Outline echoes the page after a patch. Keep just the receipt before the
  # generic MCP handling can show or save the full answer.
  def self.receipt(server, name, mode, result)
    return unless name == "update_document" && mode.in?(%w[ patch append prepend ])
    return unless server.install_entry&.fetch(:compact_document_updates, false) == true

    compact_receipt(mode, result) || {
      "receipt" => "unavailable",
      "note" => "The edit may have landed. Use fetch to check the page before retrying."
    }
  end

  def self.compact_receipt(mode, result)
    return if result.key?("structuredContent")

    blocks = Array(result["content"])
    patch = mode == "patch"
    return unless blocks.size == (patch ? 2 : 1)
    return unless blocks.all? { |block| block.is_a?(Hash) && block["type"] == "text" && block["text"].is_a?(String) }

    payload = JSON.parse(blocks.first["text"])
    return unless payload.is_a?(Hash)

    document = patch ? payload["document"] : (payload if payload["success"] == true)
    return unless document.is_a?(Hash)

    metadata = document.slice("id", "title", "url")
    return unless metadata.size == 3 && metadata.values.all?(String)

    { "success" => true, **metadata }
  rescue JSON::ParserError
    report_invalid_json
    nil
  end
  private_class_method :compact_receipt

  def self.report_invalid_json
    raise JSON::ParserError, "Wiki update response is not valid JSON", cause: nil
  rescue JSON::ParserError => safe
    Rails.error.report(safe, handled: true)
  end
  private_class_method :report_invalid_json
end
