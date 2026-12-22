# What a visitor sent from a published page's form, kept as sent and handed
# to the page's agent as untrusted words (PageResponseJob).
class Page::Response < ApplicationRecord
  LIMIT = 20_000 # bytes of JSON; a bigger post is refused, never cut

  belongs_to :page

  def text = "Response to your page \"#{page.title}\" (#{page.url}):\n#{JSON.pretty_generate(fields)}"
end
