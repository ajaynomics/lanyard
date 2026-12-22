module ApplicationHelper
  # How long a notice toast stays before removing itself (layouts/_flash,
  # toast_controller.js). System tests set this to 0 so a slow runner never
  # loses a flash before an assertion reads it.
  mattr_accessor :toast_dismiss_ms, default: 6000

  # How the app presents itself here: the install's name and colour, or the
  # workspace's own where its owner set them (Brand).
  def brand = Current.workspace&.brand || Brand.install

  # The deployment's name (APP__NAME), or its workspace's own, for its screens.
  def app_name = brand.name

  # The deployment's one line (APP__DESCRIPTION) and the image a shared link shows (APP__SHARE_IMAGE).
  def app_description = DurableAssistants.config(:app, :description)
  def share_image = DurableAssistants.config(:app, :share_image)
  def share_image_alt = DurableAssistants.config(:app, :share_image_alt)
  def share_title = DurableAssistants.config(:app, :share_title, default: app_name)

  # A zone in words as PhoneNumberOrder::Place.zone_words says it ("Eastern time"), never an abbreviation such as EST
  # or a Rails name, on every page and in the time zone choices (TimeZonesHelper). The zone is a Rails name
  # ("Eastern Time (US & Canada)"), a tz one or an ActiveSupport::TimeZone.
  def time_zone_in_words(zone) = PhoneNumberOrder::Place.zone_words(Time.find_zone!(zone).tzinfo.name)

  # A time in a zone as people say it, the zone in words ("9:10 pm Eastern time"), after its date where `date` gives
  # one ("Tue 17 Nov, 8 am Eastern time").
  def time_in_zone(time, zone, date: nil)
    local = time.in_time_zone(zone)
    "#{local.strftime(date.to_s)}#{time_of_day(local)} #{time_zone_in_words(zone)}"
  end

  # A clock time as people say it: "8 am" on the hour, "11:40 pm" off it; the am or pm lowercase, as a routine's is.
  def time_of_day(time) = time.strftime(time.min.zero? ? "%-l %P" : "%-l:%M %P")

  # A page's address at the install's own URL (APP__URL), as a shared link names it, whatever host the request came by.
  def install_url(path) = URI.join(DurableAssistants.config(:app, :url).presence || root_url, path).to_s

  # The office's paperwork look and words, where the install opts in (APP__PAPERWORK_LOOK).
  def paperwork_look? = DurableAssistants.config(:app, :paperwork_look)

  # The assistant as Settings say her: "her" and "she" with the paperwork look, "its" and "it" without.
  def her = paperwork_look? ? "her" : "its"
  def she = paperwork_look? ? "she" : "it"

  # Code in a fence longer than any run of backticks inside it, so the
  # Markdown renderer's highlighter colours it and nothing in it ends it.
  def fenced_code(code, language = "")
    fence = "`" * [ 3, code.scan(/`+/).map(&:size).max.to_i + 1 ].max
    markdown("#{fence}#{language}\n#{code}\n#{fence}")
  end

  # The header's icon, in the workspace's own colour where it has one.
  def brand_icon_path = brand.accent_hue == Brand.install.accent_hue ? "/icons/favicon.svg" : "/icons/favicon.svg?hue=#{brand.accent_hue}"

  MARKDOWN_TAGS = %w[ p br strong em del a code pre span blockquote ul ol li h1 h2 h3 h4 h5 h6 hr div table thead tbody tr th td sup section input ].freeze
  MARKDOWN_ATTRIBUTES = %w[ href lang class title target rel type checked disabled tabindex ].freeze
  URL = %r{\bhttps?://[^\s<>"]+}
  SHOWN_URL = 40 # characters of a bare link shown, the rest in its title

  # Model output is untrusted: raw HTML is dropped by the renderer, and what it
  # produces is sanitized again to a small allow-list. A fenced block in a
  # language the highlighter knows comes back as spans named by the grammar's
  # scopes (an empty theme), which components.css colours from the tokens;
  # a class can only come from the renderer, since raw HTML never gets through.
  # No heading anchors: the sanitizer would leave each an empty, unnamed link.
  def markdown(text)
    html = Markdown.to_html(text.to_s, options: { render: { unsafe: false },
      extension: { table: true, strikethrough: true, autolink: true, tasklist: true, footnotes: true, header_ids: nil } },
      plugins: { syntax_highlighter: { theme: "" } })
    sanitize(readable(html), tags: MARKDOWN_TAGS, attributes: MARKDOWN_ATTRIBUTES)
  end

  # Words a person or a channel sent, kept exactly as they are (the composer
  # and the echo read them back), with their links live.
  def linked(text)
    safe_join(text.to_s.split(/(#{URL})/o).each_slice(2).flat_map do |words, url|
      next [ words ] unless url
      url, after = url_and_after(url)
      [ words, link_to(url, url, target: "_blank", rel: "noopener noreferrer"), after ]
    end)
  end

  # Links the install's support address inside plain UI words, keeping everything else escaped.
  def link_support(text)
    address = DurableAssistants.config(:app, :support_address).to_s
    return text.to_s if address.blank? || !text.to_s.include?(address)

    before, after = text.to_s.split(address, 2)
    safe_join([ before, mail_to(address), after ])
  end


  # One reply's usage, for a muted line under it: "1,204 in · 312 out · about
  # $0.02 at API prices". Tokens in count the cached prompt too. A cost shows
  # only when the model has prices; it is an estimate, not a bill.
  def usage_line(usage)
    return if usage.blank? || usage["totalTokens"].to_i.zero?
    tokens_in = usage.values_at("input", "cacheRead", "cacheWrite").sum(&:to_i)
    parts = [ "#{number_with_delimiter(tokens_in)} in", "#{number_with_delimiter(usage["output"].to_i)} out" ]
    parts << "#{usage_cost(usage["cost"])} at API prices" if usage["cost"]
    parts.join(" · ")
  end

  # "about $0.02", or "under $0.01" where "about" would be wrong.
  def usage_cost(cost)
    cost < 0.01 ? "under $0.01" : "about #{number_to_currency(cost)}"
  end

  # "Notes file: AGENTS.md, 3 KB", and why one too large was not read.
  def notes_file_line(bytes)
    size = bytes < 1.kilobyte ? "under 1 KB" : "#{(bytes / 1024.0).ceil} KB"
    too_large = ", too large to read (up to #{Computer::NOTES_FILE_LIMIT / 1.kilobyte} KB)" if bytes > Computer::NOTES_FILE_LIMIT
    "Notes file: AGENTS.md, #{size}#{too_large}"
  end

  # "900", "84k", "1M", "1.05M".
  def thousands(tokens)
    if tokens < 1_000 then tokens.to_s
    elsif tokens < 1_000_000 then "#{(tokens / 1_000.0).round}k"
    else "#{number_with_precision(tokens / 1_000_000.0, precision: 2, strip_insignificant_zeros: true)}M"
    end
  end

  # Why a run stopped, in words a person can act on (Conversation::Failure).
  def failure_text(reason, conversation = nil) = Conversation::Failure.text(reason, conversation)

  # A tool's name as the person reads it: "Ran remember note", "Running code…".
  # "code" for a code mode script, "helper" for a sub-agent; an MCP tool reads as its own name with its
  # server after it: "read wiki structure (deepwiki)". use_tool reads as the tool it calls.
  def tool_label(name, arguments = nil)
    case name.to_s
    when "use_tool" then arguments.is_a?(Hash) && arguments["name"].is_a?(String) ? tool_label(arguments["name"]) : "use tool"
    when "codemode" then "code"
    when "subagent" then "helper"
    when /\Amcp__([a-z0-9]+(?:_[a-z0-9]+)*)__(.+)\z/ then "#{$2.humanize(capitalize: false)} (#{$1})"
    else name.to_s.humanize(capitalize: false)
    end
  end

  # A call's line, "bash: Check git status": a bash call says the summary the model gave it, if any,
  # cut short; any other call reads as its label. Bash only: code mode's
  # script is raw text on some models, with nowhere to put one.
  def call_title(name, arguments)
    summary = arguments["summary"] if name == "bash" && arguments.is_a?(Hash) && arguments["summary"].is_a?(String)
    summary = summary.squish.truncate(60, omission: "…").presence if summary
    [ tool_label(name, arguments), summary ].compact.join(": ")
  end

  private
    # What the renderer makes, as a thread reads it: a link leaves the app in
    # a new tab, a bare one shows its address short; a picture from elsewhere
    # is a link to it, never loaded; a footnote is its number, its note below,
    # with no anchors to clash between replies on one page; a task's box
    # can't be ticked here.
    def readable(html)
      fragment = Nokogiri::HTML5.fragment(html)
      fragment.css("img").each { it.replace(fragment.document.create_element("a", "Picture: #{it["alt"].presence || it["src"]}", href: it["src"])) }
      fragment.css("a[data-footnote-ref]").each { it.replace(it.text) }
      fragment.css("a[data-footnote-backref]").each(&:remove)
      fragment.css("[id]").each { it.remove_attribute("id") }
      fragment.css("input").each { it["type"], it["disabled"] = "checkbox", "" }
      fragment.css("a[href^='http://'], a[href^='https://']").each do |link|
        link["target"], link["rel"] = "_blank", "noopener noreferrer"
        link.content, link["title"] = short_url(link["href"]), link["href"] if [ link.text, "http://#{link.text}" ].include?(link["href"])
      end
      # The wrapper can scroll by keyboard without changing the table's display.
      fragment.css("table").each { it.wrap('<div class="ui-markdown__table" tabindex="0"></div>') }
      fragment.to_html
    end

    # A sentence's last mark isn't the link's, nor a closing bracket the link
    # didn't open: "(see https://example.com/a_(b))." links .../a_(b).
    def url_and_after(url)
      after = +""
      while url.match?(/[.,;:!?'"\])]\z/) && !(url.end_with?(")") && url.count("(") >= url.count(")"))
        after.prepend(url[-1])
        url = url[0..-2]
      end
      [ url, after ]
    end

    def short_url(url) = url.sub(%r{\Ahttps?://(www\.)?}, "").delete_suffix("/").truncate(SHOWN_URL, omission: "…")
end
