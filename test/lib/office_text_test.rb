require "test_helper"
require "tempfile"
require "zip"

class OfficeTextTest < ActiveSupport::TestCase
  test "corrupt zip reports Zip::Error via Rails.error without quoting content or path and returns nil" do
    file = Tempfile.new([ "corrupt", ".docx" ], binmode: true)
    file.write("not a zip secret-doc-words")
    file.flush

    report = assert_error_reported(RuntimeError) do
      assert_nil DurableAssistants::OfficeText.of(file.path, "docx")
    end

    assert report.handled
    assert_includes report.error.message, "Zip::Error"
    assert_not_includes report.inspect, "secret-doc-words"
    assert_not_includes report.inspect, file.path
  ensure
    file&.close!
  end

  test "malformed XML in office archive reports Nokogiri::XML::SyntaxError without quoting content and returns nil" do
    file = build_docx("<w:document><unclosed>secret-xml-words")

    report = assert_error_reported(RuntimeError) do
      assert_nil DurableAssistants::OfficeText.of(file.path, "docx")
    end

    assert report.handled
    assert_includes report.error.message, "Nokogiri::XML::SyntaxError"
    assert_not_includes report.inspect, "secret-xml-words"
    assert_not_includes report.inspect, file.path
  ensure
    file&.close!
  end

  test "valid docx extracts text without reporting an error" do
    xml = '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Hello</w:t></w:r></w:p></w:body></w:document>'
    file = build_docx(xml)

    assert_no_error_reported do
      assert_equal "Hello", DurableAssistants::OfficeText.of(file.path, "docx")
    end
  ensure
    file&.close!
  end

  test "oversized XML entry returns nil without reporting an error" do
    buffer = Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry("word/document.xml")
      chunk = " " * 1.megabyte
      21.times { zip.write(chunk) }
    end
    file = Tempfile.new([ "oversized", ".docx" ], binmode: true)
    file.write(buffer.string)
    file.flush

    assert_operator file.size, :<, 100.kilobytes
    assert_no_error_reported do
      assert_nil DurableAssistants::OfficeText.of(file.path, "docx")
    end
  ensure
    file&.close!
  end

  private
    def build_docx(xml)
      file = Tempfile.new([ "office", ".docx" ], binmode: true)
      Zip::OutputStream.open(file.path) do |zip|
        zip.put_next_entry("word/document.xml")
        zip.write(xml)
      end
      file
    end
end
