module LegalPagesHelper
  FRENCH = "fr-CA: "

  # One of the install's legal pages (LegalText), as a reply's markdown is rendered, where a
  # paragraph opening with "fr-CA: " is the French beside the English: marked
  # lang="fr-CA" for screen readers and translators, the marker dropped.
  # Raw HTML never gets through the renderer, so the file can't carry the attribute itself.
  def legal_page(name)
    fragment = Nokogiri::HTML5.fragment(markdown(LegalText.read(name)))
    fragment.css("p").each do |paragraph|
      words = paragraph.children.first
      next unless words&.text? && words.content.start_with?(FRENCH)

      words.content = words.content.delete_prefix(FRENCH)
      paragraph["lang"] = "fr-CA"
    end
    sanitize(fragment.to_html, tags: ApplicationHelper::MARKDOWN_TAGS, attributes: ApplicationHelper::MARKDOWN_ATTRIBUTES)
  end
end
