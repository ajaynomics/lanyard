require "test_helper"

# Google asks for the least it can: Gmail reads and drafts, and Drive reaches
# only the files the app made or was given. A restricted Drive scope needs a
# security assessment, so none is ever asked for.
class GoogleScopesTest < ActiveSupport::TestCase
  GOOGLE = "https://www.googleapis.com/auth/"
  RESTRICTED_DRIVE = %r{auth/drive(?![\w.])|drive\.readonly}

  test "the gallery's Gmail reads and composes, without gmail.modify" do
    assert_equal %w[ gmail.readonly gmail.compose ].map { GOOGLE + it }, scope(:gmail)
  end

  test "the gallery's Drive is drive.file only, with no every-file entry" do
    assert_equal [ "#{GOOGLE}drive.file" ], scope(:drive)
    assert_nil gallery[:drive_full]
  end

  test "self-serve Drive asks for drive.file" do
    assert_equal "#{GOOGLE}drive.file", McpServer::SelfServe::DRIVE_SCOPE
  end

  test "no restricted Drive scope appears in app, lib or config" do
    found = %w[ app lib config ].flat_map { Rails.root.glob("#{it}/**/*").select(&:file?) }.filter_map do |path|
      path.relative_path_from(Rails.root).to_s if path.binread.force_encoding(Encoding::UTF_8).scrub.match?(RESTRICTED_DRIVE)
    end
    assert_empty found
  end

  private
    def gallery = DurableAssistants.config(:connectors, :gallery)
    def scope(key) = gallery.dig(key, :scope).split
end
