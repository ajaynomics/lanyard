require "test_helper"

class ApplicationHelperTest < ActionView::TestCase
  test "a tool's label reads as words, an MCP tool's with its server after it" do
    assert_equal "remember note", tool_label("remember_note")
    assert_equal "code", tool_label("codemode")
    assert_equal "helper", tool_label("subagent")
    assert_equal "web search", tool_label("web_search")
    assert_equal "read wiki structure (deepwiki)", tool_label("mcp__deepwiki__read_wiki_structure")
    assert_equal "list issues (my_github)", tool_label("mcp__my_github__list_issues")
  end

  # Harness upgrade #6: bash only; codemode's OpenAI grammar can't carry a summary.
  test "a bash call's title says its summary after the tool, squished, whole and cut at 60; any other call reads as its label" do
    assert_equal "bash: Check git status", call_title("bash", { "command" => "git status", "summary" => "  Check\n git   status " })
    assert_equal "bash", call_title("bash", { "command" => "git status" })
    assert_equal "bash", call_title("bash", { "command" => "git status", "summary" => " " })
    assert_equal "bash", call_title("bash", { "command" => "git status", "summary" => [ "Check" ] })
    assert_equal "bash", call_title("bash", nil)
    assert_equal "code", call_title("codemode", { "code" => "1", "summary" => "Count files" })
    # Nothing in a summary is masked (18 Dec: "remove error reporting scrubbing").
    assert_equal "bash: Use sk-ant-api03-FakeExample0000MadeUp1111", call_title("bash", { "summary" => "Use sk-ant-api03-FakeExample0000MadeUp1111" })
    long = call_title("bash", { "summary" => "word " * 30 })
    assert_equal 66, long.length
    assert long.end_with?("…")
  end

  test "a time in a zone reads as people say it, the zone in words, after its date when asked" do
    at = Time.utc(2026, 12, 8, 5, 40)
    assert_equal "9:40 pm Pacific time", time_in_zone(at, "Pacific Time (US & Canada)")
    assert_equal "11:40 pm Saskatchewan time", time_in_zone(at, "Saskatchewan")
    assert_equal "Mon 7 Dec, 9:40 pm Pacific time", time_in_zone(at, "Pacific Time (US & Canada)", date: "%a %-d %b, ")
    assert_equal "9 pm Pacific time", time_in_zone(at.change(min: 0), "Pacific Time (US & Canada)"), "on the hour, no :00"
    assert_equal "8 am Eastern time", time_in_zone(Time.utc(2026, 12, 8, 13, 0), "Eastern Time (US & Canada)")
    assert_equal "8 am", time_of_day(Time.utc(2026, 12, 8, 8))
    assert_equal "9:10 pm", time_of_day(Time.utc(2026, 12, 8, 21, 10))
  end

  test "a stop reason reads as words, a usage limit as what to do about it" do
    assert_equal "model error", failure_text("model_error")
    assert_match "usage limit is reached", failure_text("rate_limited")
    assert_match "this model isn’t connected here.", failure_text("credential_missing")
    with_setting(:app, :name, "Example") do
      assert_equal "I can’t use my computer right now, and the Example team has been told.", failure_text("computers_busy")
    end
    assert_equal "this agent’s computer couldn’t be started. Try again shortly, or turn the computer off in the agent’s settings.", failure_text("computer_unavailable")
    assert_equal "this computer is being rebuilt; try again shortly.", failure_text("computer_held")
    assert_match "hit the safety stop on model requests", failure_text("request_limit")
    assert_match "sent nothing for five minutes", failure_text("request_timeout")
  end

  test "code is highlighted by class, and the model's own markup still never gets through" do
    html = markdown("```ruby\ndef greet = 1 # hi\n```\n\n<span class=\"x\" onclick=\"steal()\">raw</span>")
    assert_match %r{\A<pre class="syntax-highlighting" lang="ruby">}, html
    assert_match %r{<span class="keyword[^"]*">def</span>}, html
    assert_no_match(/onclick|style=|class="x"/, html)
  end

  test "a link opens in a new tab; a bare one shows its address short, the whole in its title" do
    html = markdown("Pages: https://company-wiki.example.com/doc/people-1ClS8ajGbo-and-more, [the docs](https://example.com/a), www.example.com and [here](/agents).")
    assert_dom_equal <<~HTML.squish, html.squish
      <p>Pages: <a href="https://company-wiki.example.com/doc/people-1ClS8ajGbo-and-more" target="_blank" rel="noopener noreferrer"
        title="https://company-wiki.example.com/doc/people-1ClS8ajGbo-and-more">company-wiki.example.com/doc/people-1Cl…</a>,
      <a href="https://example.com/a" target="_blank" rel="noopener noreferrer">the docs</a>,
      <a href="http://www.example.com" target="_blank" rel="noopener noreferrer" title="http://www.example.com">example.com</a>
      and <a href="/agents">here</a>.</p>
    HTML
  end

  test "a picture from elsewhere is a link, never loaded; tasks keep their boxes; a footnote is its number and its note" do
    assert_dom_equal '<p><a href="https://example.com/cat.png" target="_blank" rel="noopener noreferrer">Picture: a cat</a></p>',
      markdown("![a cat](https://example.com/cat.png)").strip
    tasks = markdown("- [ ] call the bank\n- [x] book flights")
    assert_select_in tasks, "li input[type=checkbox][disabled]:not([checked])", count: 1
    assert_select_in tasks, "li input[type=checkbox][disabled][checked]", count: 1
    notes = markdown("Booked[^1]\n\n[^1]: the confirmation email")
    assert_match %r{Booked<sup class="footnote-ref">1</sup>}, notes
    assert_match "the confirmation email", notes
    assert_no_match(/\bid=|href="#/, notes)
  end

  test "a link can't be a script, and the model's own inputs never get through" do
    assert_no_match(/javascript/, markdown("[x](javascript:alert(1))"))
    assert_no_match(/<input/, markdown("<input type=\"text\" name=\"q\">"))
  end

  test "words a person or channel sent stay exactly as sent, their links live" do
    html = linked("see https://example.com/x, and <b>bold</b> (https://example.com/a_(b)).")
    assert_equal "see https://example.com/x, and <b>bold</b> (https://example.com/a_(b)).", Nokogiri::HTML5.fragment(html).text
    assert_equal [ "https://example.com/x", "https://example.com/a_(b)" ], Nokogiri::HTML5.fragment(html).css("a[target=_blank]").map { it["href"] }
    assert_no_match(/<b>/, html)
  end

  test "a zone reads in the words Settings and the time zone choices use, from a Rails name, a tz name or a zone" do
    assert_equal "Eastern time", time_zone_in_words("Eastern Time (US & Canada)")
    assert_equal "Eastern time", time_zone_in_words("America/Toronto")
    assert_equal "Saskatchewan time", time_zone_in_words("Saskatchewan")
    assert_equal "Saskatchewan time", time_zone_in_words(ActiveSupport::TimeZone["Saskatchewan"])
    assert_equal "9:10 pm Saskatchewan time", time_in_zone(Time.utc(2026, 12, 8, 3, 10), "Saskatchewan")
  end

  private
    def assert_select_in(html, selector, **options) = assert_equal(options[:count], Nokogiri::HTML5.fragment(html).css(selector).size, selector)
end
