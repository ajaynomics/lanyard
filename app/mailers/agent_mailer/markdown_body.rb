class AgentMailer::MarkdownBody
  TAGS = %w[ p br strong ol ul li a table thead tbody tr th td ].freeze

  def self.render(text)
    html = Commonmarker.to_html(text, options: {
      render: { unsafe: false, escaped_char_spans: false },
      extension: { table: true, autolink: true, strikethrough: false, tasklist: false, header_ids: nil, shortcodes: false }
    }, plugins: {})
    fragment = Nokogiri::HTML5.fragment(html)
    fragment.css("a[href]").each do |link|
      link.remove_attribute("href") unless allowed_link?(link["href"])
    end
    ActionController::Base.helpers.sanitize(fragment.to_html, tags: TAGS, attributes: %w[ href ])
  end

  # Rails also permits relative URLs and schemes that aren't useful in this mail.
  def self.allowed_link?(href)
    case uri = URI.parse(href)
    when URI::HTTP then uri.host.present?
    when URI::MailTo then uri.to.present?
    else false
    end
  rescue URI::Error
    false
  end
  private_class_method :allowed_link?
end
