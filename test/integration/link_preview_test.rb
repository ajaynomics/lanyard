require "test_helper"

# A link to the app, sent to someone or posted, showed a bare address: the page
# had no preview tags, and its line was the same for every deployment.
class LinkPreviewTest < ActionDispatch::IntegrationTest
  test "a shared link shows the deployment's name, line and image" do
    with_setting(:app, :name, "Acme") do
      with_setting(:app, :description, "Your new hire, ready today.") do
        with_setting(:app, :share_image, "https://acme.example/og.png") do
          get sign_in_path

          assert_select "meta[name=description][content=?]", "Your new hire, ready today."
          assert_select "meta[property='og:title'][content=?]", "Acme"
          assert_select "meta[property='og:site_name'][content=?]", "Acme"
          assert_select "meta[property='og:description'][content=?]", "Your new hire, ready today."
          assert_select "meta[property='og:url'][content=?]", root_url
          assert_select "meta[property='og:image'][content=?]", "https://acme.example/og.png"
          assert_select "meta[name='twitter:card'][content=?]", "summary_large_image"

          get pwa_manifest_path(format: :json)
          assert_equal "Your new hire, ready today.", response.parsed_body["description"]
        end
      end
    end
  end

  test "without an image the preview is the name and line alone" do
    with_setting(:app, :share_image, nil) do
      get sign_in_path

      assert_select "meta[property='og:description']"
      assert_select "meta[property='og:image']", count: 0
      assert_select "meta[name='twitter:card'][content=?]", "summary"
    end
  end
end
