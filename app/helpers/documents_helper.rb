module DocumentsHelper
  def document_code(document) = fenced_code(document.body, document.language)

  # Its length, as a person reads it: "1,204 characters".
  def document_size(document) = "#{number_with_delimiter(document.size)} #{"character".pluralize(document.size)}"

  # The frame beside a thread that the canvas opens in.
  def canvas_frame_id(conversation) = dom_id(conversation, :canvas)
end
