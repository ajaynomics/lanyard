require "test_helper"

class LegalPagesHelperTest < ActionView::TestCase
  include ApplicationHelper
  test "only a paragraph opening with the marker is French; one with the marker further in is left as written" do
    folder = Rails.root.join("tmp/legal-marker-#{Process.pid}").tap(&:mkpath)
    folder.join("terms.md").write("fr-CA: Bonjour.\n\n**Note** fr-CA: Hello.\n")

    page = with_setting(:app, :legal_dir, folder.to_s) { Nokogiri::HTML5.fragment(legal_page("terms.md")) }

    assert_equal [ [ "Bonjour.", "fr-CA" ], [ "Note fr-CA: Hello.", nil ] ], page.css("p").map { [ it.text, it["lang"] ] }
  ensure
    folder&.rmtree
  end
end
