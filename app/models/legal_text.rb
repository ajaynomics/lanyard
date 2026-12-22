# The install's own Terms and Privacy: markdown files in the folder APP__LEGAL_DIR names (privacy.md, terms.md and
# terms.fr-CA.md), word for word as the install approved them. They are the install's, not this app's, which ships
# none. Unset, the default, there are no legal pages (LegalPagesController) and the sign-in page links none.
module LegalText
  def self.on? = dir.present?

  # A relative folder is read from the app's root.
  def self.dir = DurableAssistants.config(:app, :legal_dir).presence&.then { Rails.root.join(it) }

  def self.read(name) = dir.join(name).read

  # The Terms a person agrees to, by the date the English page shows; nil where the install has none.
  def self.terms_version = (read("terms.md")[/^Last updated: (.+)$/, 1] if on?)
end
