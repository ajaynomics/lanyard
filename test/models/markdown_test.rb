require "test_helper"

# Commonmarker 3 renders plain CommonMark unless told otherwise (its UPGRADING.md):
# no line breaks, strikethrough, shortcodes, heading ids or highlighting. Every
# place Core renders Markdown keeps what 2.x gave it.
class MarkdownTest < ActiveSupport::TestCase
  test "a reply's words keep their line breaks, strikethrough and shortcodes as text, for a notice, a text and a call" do
    assert_equal "Old plan 🎉", Message.plain_text("~~Old~~ plan :tada:")
    assert_equal "Done not yet", Message.text_body("Done ~~not~~ yet")
    assert_equal "First line. second line.", Agent::VoiceCall::Speech.prepare("First line\nsecond line")
  end

  test "an email body and the chat keep a line break as a break" do
    assert_equal 1, Nokogiri::HTML5.fragment(AgentMailer::MarkdownBody.render("Hi\nthere")).css("p br").size
    assert_equal 1, Nokogiri::HTML5.fragment(ApplicationController.helpers.markdown("Hi\nthere")).css("p br").size
  end

  test "a page's headings keep their ids and its code its language" do
    html = Nokogiri::HTML5.fragment(Page.new(format: "markdown", body: "# Plan\n\n```ruby\nx = 1\n```").rendered_body)
    assert_equal 1, html.css("h1#plan").size
    assert_equal 1, html.css("pre[lang=ruby]").size
  end
end
