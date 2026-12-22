require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class PagesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @agent = create_user(name: "Alice").agents.sole
    @conv = create_conversation(@agent)
    pick(@agent)
  end
  teardown { remove_sidecar_settings }

  test "agent pages" do
    ac = ActionController::Base
    prev = ac.allow_forgery_protection
    with_setting(:app, :url, "https://a.test") do
      out = pub("R1", "# R1\n\n<script>no_script_here</script><b onclick=x><label for=n>N</label><textarea name=n></textarea>")
      u = out.dig(:result, "url")
      assert_equal [ "done", false ], [ out[:status], out[:isError] ]
      assert_match %r{\Ahttps://a\.test/p/\w{24,64}\z}, u
      tok = u.split("/p/").last
      ac.allow_forgery_protection = true
      get "/p/#{tok}"
      h = response.headers
      assert_equal [ 200, "noindex, nofollow", "no-referrer", true, "default-src 'none'; style-src 'self'; img-src 'self' data:; form-action 'self'; frame-ancestors 'none'; base-uri 'none'" ], [ response.status, h["X-Robots-Tag"], h["Referrer-Policy"], h["Cache-Control"].include?("no-store"), h["Content-Security-Policy"] ]
      sel(1, "meta[name=robots][content*=noindex]", "form[action='/p/#{tok}/responses'][method=post]", "form input[name=authenticity_token]", "form h1", "form label[for=n]", "form textarea[name=n]")
      assert_equal [ u, 1, [] ], [ url(" R1 ", "Up"), @agent.pages.count, %w[ no_script_here onclick ].select { response.body.include?(it) } ]
      get "/p/#{tok}"
      assert_includes response.body, "Up"
    ensure
      ac.allow_forgery_protection = prev
    end

    get url("H", "<form action=//e.test><script>js1</script><style>a{}</style><iframe src=//e.test></iframe><p onclick=x style=color:red>P</p><select name=v><option></select><input name=c onfocus=x><a href=javascript:x()>b</a><button formaction=//e.test>Go</button></form>", "html")
    sel(0, "script", "style", "iframe")
    sel(1, "form", "select[name=v] option", "input[name=c]", "button")
    assert_equal [ 1, [] ], [ response.body.scan("<form").size, %w[ js1 e.test onclick onfocus formaction javascript: color:red ].select { response.body.include?(it) } ]
    assert pub(" ", "ok")[:isError]

    b = create_user(name: "B").agents.sole
    c = create_conversation(b)
    assert pub("S", "B2", conv: c)[:isError]
    pick(b)
    u1, u2 = url("S", "A1"), url("S", "B2", conv: c)
    refute_equal u1, u2
    get u1
    # Read from the page's own words, not the whole response: its form posts to /p/<token>, and a random token can
    # hold "B2" (about 1 run in 100; 638c3c112).
    shown = css_select(".ui-markdown").text
    assert_includes shown, "A1"
    assert_not_includes shown, "B2"
    m = "/p/#{"x" * 32}"
    assert_equal [ 404, 404, 429 ], [ (get "/p/bad"), (25.times.map { get m }.last), (get m) ]
  end

  private
    def pick(a) = a.update!(tool_names: a.tool_names | %w[ publish_page ])
    def sel(n, *qs) = qs.each { assert_select it, n }
    def url(...) = pub(...).dig(:result, "url")
    def pub(t, b, f = "markdown", conv: @conv)
      a = { "title" => t, "body" => b, "format" => f }
      p = invocation_payload(conv, tool: "publish_page", arguments: a, call_id: SecureRandom.hex(4))
      Invocation.receive(conv, task_id: p[:taskId], call_id: p[:callId], tool: "publish_page", arguments: a, digest: p[:digest])
    end
end
