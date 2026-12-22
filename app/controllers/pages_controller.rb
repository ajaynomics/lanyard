class PagesController < ApplicationController
  allow_unauthenticated_access
  rate_limit to: 30, within: 1.minute, name: "pages"
  rate_limit to: 10, within: 1.minute, name: "page_responses", only: :respond
  # No referrer means Origin "null"; Sec-Fetch-Site still refuses other sites (as SignInLinks::FillsController).
  self.forgery_protection_origin_check = false
  layout "outside"
  before_action do
    no_store
    response.headers.merge!("Referrer-Policy" => "no-referrer", "X-Robots-Tag" => "noindex, nofollow", "Content-Security-Policy" => "default-src 'none'; style-src 'self'; img-src 'self' data:; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
  end

  def show = (@page = Page.find_by_token(params[:token]) or head :not_found) # tenancy-ok: token

  # A visitor's answers, kept and handed to the page's agent only.
  def respond
    page = Page.find_by_token(params[:token]) or return head :not_found # tenancy-ok: token
    fields = request.request_parameters.except("authenticity_token", "_method")
    return head :content_too_large if fields.to_json.bytesize > Page::Response::LIMIT
    PageResponseJob.perform_later(page.responses.create!(fields:))
    render :sent
  end
end
