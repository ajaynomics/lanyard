# The install's Terms and Privacy: two plain pages, open to anyone, of its own
# words in APP__LEGAL_DIR (LegalText). Elsewhere neither is there, so another
# install shows nothing of this one's.
class LegalPagesController < ApplicationController
  allow_unauthenticated_access

  before_action { head :not_found unless LegalText.on? }

  def terms
  end

  def terms_fr
  end

  def privacy
  end

  def sms
  end

  private
    # Public legal pages (including carrier and compliance crawlers with truncated
    # mobile Safari User-Agents) answer 200 rather than 406.
    def allow_browser(...) = nil
end
