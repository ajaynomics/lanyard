class Tool::PublishPage < Tool
  description "Publish or update your page by title."
  argument :title, :string, min_length: 1, max_length: 200
  argument :body, :string, min_length: 1, max_length: Page::BODY_LIMIT
  argument :format, :string, required: false, enum: Page::FORMATS

  def call(title:, body:, format: "markdown")
    raise Refusal, "Blank." if title.to_s.squish.blank? || body.to_s.blank?
    p = agent.pages.find_or_initialize_by(title: title.squish)
    raise Refusal, p.errors.full_messages.to_sentence unless p.update(body:, format:)
    { id: p.id, title: p.title, format: p.format, url: p.url }
  end
end
