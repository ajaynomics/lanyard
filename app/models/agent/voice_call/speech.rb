# Reply words for Live. Keep Markdown's spoken phrase boundaries without
# changing the written reply or asking the speech model to read markup.
class Agent::VoiceCall::Speech
  BREAKS = %w[ br p li h1 h2 h3 h4 h5 h6 blockquote pre tr ].freeze

  def self.prepare(markdown)
    fragment = Nokogiri::HTML5.fragment(Commonmarker.to_html(markdown.to_s))
    parts = [ +"" ]
    collect(fragment, parts)
    phrases = parts.map(&:squish).compact_blank
    return phrases.first.to_s unless phrases.many?

    phrases.map { |phrase| phrase.match?(/[.!?;:…]["'”’)\]]*\z/) ? phrase : "#{phrase}." }.join(" ")
  end

  def self.collect(node, parts)
    if node.text?
      parts.last << node.text
    else
      boundary = BREAKS.include?(node.name)
      parts << +"" if boundary && parts.last.present?
      node.children.each { collect(it, parts) }
      parts << +"" if boundary && parts.last.present?
    end
  end
  private_class_method :collect
end
