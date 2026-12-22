require "test_helper"

# Telnyx's reviewers open every link in a 10DLC filing: each address Telnyx::CampaignPayload gives, in a field or within its words, its made-up
# screen link too, answers 200 here, signed out, as the install serves it with its legal pages on
# (the legal pages from the made-up install's folder: Core ships no install's own words, LegalText).
class TelnyxCampaignPayloadLinksTest < ActionDispatch::IntegrationTest
  test "every address in the filing answers 200, signed out" do
    with_setting(:app, :name, "Acorn") do
      with_setting(:app, :url, "http://www.example.com") do
        with_setting(:app, :marketing_pages, false) do
          with_setting(:app, :legal_dir, "test/fixtures/files/legal") do
            filing = Telnyx::CampaignPayload.new(brand_id: "BSYNTHETIC1").to_h
            links = filing.values.grep(String).flat_map { it.scan(%r{https?://[^\s"]+}) }.map { it.sub(/[.,;:)]+\z/, "") }.uniq

            assert_includes links, filing[:privacyPolicyLink]
            assert_includes links, filing[:termsAndConditionsLink]
            assert_includes links, "http://www.example.com/sms"
            assert_includes links, filing[:embeddedLinkSample]
            links.each do |link|
              assert_equal "www.example.com", URI(link).host, "the install's own address: #{link}"
              get URI(link).request_uri
              # With no site of its own, the install's address goes to sign-in.
              assert_response (URI(link).path.empty? ? :redirect : :success), link
              # Link checkers, a reviewer's among them, often ask with HEAD.
              head URI(link).request_uri
              assert_response (URI(link).path.empty? ? :redirect : :success), "HEAD #{link}"
            end
          end
        end
      end
    end
  end
end
