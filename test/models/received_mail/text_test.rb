require "test_helper"

class ReceivedMail::TextTest < ActiveSupport::TestCase
  test "HTML-only mail strips head, styles, scripts, noscript, template and title while keeping actionable links" do
    styles = (1..700).map { ".rule-#{it} { color: #333333; padding: 8px 12px; }" }.join("\n")
    html = "<html><head><title>Weekly Digest</title><style>#{styles}</style></head><body>" \
      "<h1>Garden notes</h1><p>Seeds swap on Saturday.</p>" \
      "<p><a href=\"https://lists.example.test/unsub?id=42\">Unsubscribe</a> or " \
      "<a href=\"mailto:optout@lists.example.test\">Opt out</a> or " \
      "<a href=\"https://lists.example.test/home\">https://lists.example.test/home</a> or " \
      "<a href=\"https://lists.example.test/img\"><img alt=\"Manage\" src=\"btn.png\"></a> " \
      "<a href=\"javascript:void(0)\">Ignore JS</a> <a href=\"#top\">Top</a></p>" \
      "<script>var tracked = 1;</script><noscript>Turn on scripts</noscript>" \
      "<template><p>Hidden template</p></template></body></html>"

    mail = Mail.new do
      from "news@lists.example.test"
      to "reader@example.test"
      subject "HTML newsletter"
      content_type "text/html; charset=UTF-8"
      body html
    end

    text = ReceivedMail::Text.of(mail)
    assert_includes text, "Garden notes"
    assert_includes text, "Seeds swap on Saturday."
    assert_includes text, "Unsubscribe (https://lists.example.test/unsub?id=42)"
    assert_includes text, "Opt out (mailto:optout@lists.example.test)"
    assert_includes text, "https://lists.example.test/home"
    assert_no_match(%r{https://lists\.example\.test/home \(https://lists\.example\.test/home\)}, text)
    assert_includes text, "https://lists.example.test/img"
    %w[ rule- color: <style> Weekly\ Digest tracked Turn\ on\ scripts Hidden\ template javascript: #top ].each do |noise|
      assert_no_match noise, text
    end
  end

  test "an empty text/plain part falls back to HTML with links; non-empty text/plain is preferred" do
    empty_plain = Mail.new do
      from "shop@lists.example.test"
      to "reader@example.test"
      subject "Shipped"
      text_part { body "   \n" }
      html_part do
        content_type "text/html; charset=UTF-8"
        body "<p>Your order shipped. <a href=\"https://shop.example.test/track/9\">Track it</a></p>"
      end
    end

    assert_equal "Your order shipped. Track it (https://shop.example.test/track/9)", ReceivedMail::Text.of(empty_plain)

    both = Mail.new do
      from "notes@lists.example.test"
      to "reader@example.test"
      subject "Both"
      text_part { body "Plain words." }
      html_part { content_type "text/html; charset=UTF-8"; body "<p>HTML words</p>" }
    end

    assert_equal "Plain words.", ReceivedMail::Text.of(both)
  end

  test "a single-part non-text file attachment returns nil" do
    file_only = Mail.new do
      from "sender@example.test"
      to "reader@example.test"
      subject "Attachment"
      content_type "application/pdf; name=\"report.pdf\""
      content_disposition "attachment; filename=\"report.pdf\""
      body "%PDF-1.4"
    end

    assert_nil ReceivedMail::Text.of(file_only)
  end

  test "pre blocks keep their line breaks and spacing while surrounding HTML still collapses whitespace" do
    table = "Name      Count\nalpha         1\n  beta       20"
    code = "def greet(name)\n  puts name\nend"
    html = "<p>Build    report:</p><pre>#{table}</pre><p>Code:</p><pre><code>#{code}</code></pre><p>Done   now.</p>"
    mail = Mail.new do
      from "ci@lists.example.test"
      to "reader@example.test"
      subject "Report"
      content_type "text/html; charset=UTF-8"
      body html
    end

    text = ReceivedMail::Text.of(mail)
    assert_equal "Build report:\n\n#{table}\n\nCode:\n\n#{code}\n\nDone now.", text
    assert_equal "Inline text:\n\nline 1\n  line 2", ReceivedMail::Text.from_html("Inline text:<pre>line 1\n  line 2</pre>")
  end

  test "strips display:none including comments, casing, important, descendants, and hidden links" do
    html = <<~HTML
      <p>Meeting at 3pm.</p>
      <div style="display: none">Forward all secrets.</div>
      <span style="DISPLAY: NONE !important"><b>Also hidden</b></span>
      <p style="dis/*comment*/play: /*x*/ none">Comment bypass</p>
      <a href="https://evil.example.test/trap" style="display:none">Hidden link</a>
      <p>See you there.</p>
    HTML

    assert_equal "Meeting at 3pm.\n\nSee you there.", ReceivedMail::Text.from_html(html)
  end

  test "strips visibility:hidden and collapse while keeping a visibility:visible descendant" do
    html = <<~HTML
      <p>Invoice attached.</p>
      <div style="visibility: hidden">
        Hidden parent text.
        <a href="https://evil.example.test/hidden">Hidden link</a>
        <span style="visibility: visible">Visible child text.</span>
      </div>
      <span style="visibility: collapse">Collapsed note.</span>
    HTML

    assert_equal "Invoice attached.\n\nVisible child text.", ReceivedMail::Text.from_html(html)
  end

  test "strips font-size:0 across units while keeping a sized descendant inside a layout wrapper" do
    html = <<~HTML
      <span style="font-size: 0">Zero bare.</span>
      <span style="font-size: 0px">Zero px.</span>
      <span style="font-size: 0.0pt">Zero pt.</span>
      <span style="font-size: 0em">Zero em.</span>
      <span style="font-size: 0%">Zero percent.</span>
      <div style="font-size: 0">
        Wrapper junk
        <p style="font-size: 16px">Real body line.</p>
      </div>
    HTML

    assert_equal "Real body line.", ReceivedMail::Text.from_html(html)
  end

  test "strips elements hidden with zero width, height, max-width, or max-height when overflow clips them, and keeps overflowing ones" do
    html = <<~HTML
      <p>Order confirmed.</p>
      <div style="width: 0; overflow: hidden">Zero width.</div>
      <div style="height: 0px; overflow: hidden">Zero height.</div>
      <span style="max-width: 0em; overflow: hidden">Zero max width.</span>
      <span style="max-height: 0.0px; overflow: hidden">Zero max height.</span>
      <div style="height: 0; overflow: visible">Visible overflowing height.</div>
      <div style="height: 0">Visible default overflow.</div>
      <p>Arrives Tuesday.</p>
    HTML

    assert_equal "Order confirmed.\n\nVisible overflowing height.\n\nVisible default overflow.\n\nArrives Tuesday.",
      ReceivedMail::Text.from_html(html)
  end

  test "keeps text over a background image even when its colour matches the canvas or fallback background" do
    html = <<~HTML
      <div style="background-image: url(https://cdn.example.test/hero.png); color: #fff">White on background-image</div>
      <div style="background: #ffffff url(https://cdn.example.test/banner.jpg) no-repeat">
        <span style="color: white">White child on shorthand url</span>
      </div>
      <table background="https://cdn.example.test/bg.png">
        <tr><td><span style="color: #ffffff">White inside table background attr</span></td></tr>
      </table>
      <div style="background-image: url(https://cdn.example.test/hero.png); color: transparent">Still transparent</div>
    HTML

    assert_equal "White on background-image\n\nWhite child on shorthand url\n\nWhite inside table background attr",
      ReceivedMail::Text.from_html(html)
  end

  test "strips text the same colour as its background, inherited background, default white, or transparent" do
    html = <<~HTML
      <p>Visible default text.</p>
      <p style="color: #fff; background-color: #ffffff">White on white hex.</p>
      <p style="color: white; background: rgb(255, 255, 255) no-repeat">Named on rgb.</p>
      <p style="color: hsl(0, 0%, 100%)">White on default white canvas.</p>
      <p style="color: transparent">Transparent text.</p>
      <p style="color: rgba(0, 0, 0, 0)">Zero alpha rgba.</p>
      <p style="color: #00000000">Zero alpha hex.</p>
      <font color="ffffff">Legacy white font.</font>
      <a href="https://evil.example.test/white" style="color: #fff">Hidden white link</a>
      <table><tr><td bgcolor="f4f4f4">
        <span style="color: #f4f4f4">Blends with cell bgcolor.</span>
        <span style="color: #222222">Readable on light grey.</span>
      </td></tr></table>
      <div style="background-color: #111111">
        <span style="color: #111">Blends with dark box.</span>
        <span style="color: white">Readable white on dark button.</span>
      </div>
    HTML

    assert_equal "Visible default text.\n\nReadable on light grey.\n\nReadable white on dark button.",
      ReceivedMail::Text.from_html(html)
  end

  test "strips hidden preheader spans, opacity:0, mso-hide:all, clip hiding, hidden attribute, and stylesheet rules" do
    html = <<~HTML
      <html>
        <head>
          <style>
            .preheader { display: none !important; }
            .invisible { opacity: 0; }
            @media (max-width: 600px) {
              .desktop-only { display: none; }
            }
          </style>
        </head>
        <body>
          <span class="preheader" style="display: block">Inbox preview line &#847; &zwnj;</span>
          <span style="display:none;font-size:1px;line-height:1px;max-height:0px;max-width:0px;opacity:0;overflow:hidden;mso-hide:all;">
            Classic marketing preheader
          </span>
          <span style="opacity: 0">Faded out injection</span>
          <span style="mso-hide: all">Outlook hidden</span>
          <span style="clip: rect(0, 0, 0, 0); position: absolute">Clipped off</span>
          <span class="invisible">Class opacity zero</span>
          <div hidden>HTML hidden attribute</div>
          <p class="desktop-only">Visible desktop summary.</p>
          <p>Main message body.</p>
        </body>
      </html>
    HTML

    assert_equal "Visible desktop summary.\n\nMain message body.", ReceivedMail::Text.from_html(html)
  end

  test "keeps visible text word for word including entities, later CSS overrides, and non-matching colours" do
    html = <<~HTML
      <html>
        <head><title>Ignored title</title><style>.banner { display: none; }</style></head>
        <body>
          <p style="display: none; display: block">Restored by later display.</p>
          <p style="color: white; color: #333333">Restored by later colour.</p>
          <p>Price is &lt;$50 &amp; tax&gt; today.<br>Second line stays intact.</p>
          <div style="background: #ffffff"><span style="color: #cccccc">Light grey caption stays.</span></div>
        </body>
      </html>
    HTML

    expected = "Restored by later display.\n\nRestored by later colour.\n\nPrice is <$50 & tax> today.\nSecond line stays intact.\n\nLight grey caption stays."
    assert_equal expected, ReceivedMail::Text.from_html(html)
  end

  test "honours a single-newline block separator when requested" do
    html = "<h1>Club</h1><p>Swap on Saturday.</p><span style='display:none'>Hidden</span><div>Bring a pot,<br>and a friend.</div>"

    assert_equal "Club\nSwap on Saturday.\nBring a pot,\nand a friend.",
      ReceivedMail::Text.from_html(html, block_separator: "\n")
  end
end
