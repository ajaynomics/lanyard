# Markdown to HTML with what Commonmarker 2.x turned on by itself, which 3.0
# leaves off (its UPGRADING.md): a line break as a break, GitHub's tables,
# strikethrough, links, task lists, shortcodes, heading ids, and highlighting.
# A caller's own options win, key by key; nil leaves one off, as in 2.x.
module Markdown
  OPTIONS = {
    render: { hardbreaks: true, github_pre_lang: true, escaped_char_spans: true, width: 80 },
    extension: { strikethrough: true, table: true, autolink: true, tasklist: true, shortcodes: true, header_ids: "" }
  }.freeze
  PLUGINS = { syntax_highlighter: { theme: "base16-ocean.dark" } }.freeze

  def self.to_html(text, options: {}, plugins: PLUGINS)
    Commonmarker.to_html(text, options: OPTIONS.deep_merge(options), plugins:)
  end
end
