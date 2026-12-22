# Readable text of an email: its text/plain part when non-blank, otherwise its
# HTML converted to visible text with actionable links kept and hidden CSS text
# stripped. Shared by incoming mail delivery (ReceivedMail), the agent's mailbox
# reader (Tool::ReadOwnMail), and Gmail (DurableAssistants::Google::Gmail).
module ReceivedMail::Text
  LINK_SCHEME = /\A(?:https?:|mailto:)/i

  module_function

  def of(mail)
    if mail.multipart?
      plain = utf8(mail.text_part&.decoded)
      return plain if plain.present?
      from_html(utf8(mail.html_part&.decoded))
    elsif ReceivedMail::Files.file?(mail)
      nil
    elsif mail.mime_type == "text/html"
      from_html(utf8(mail.decoded))
    else
      utf8(mail.decoded)
    end
  end

  # The words a person sees: no head, style, script, noscript, template, title
  # or hidden CSS text; actionable links kept inline beside their text;
  # preformatted blocks keep their line breaks and spacing; a line for each
  # break and a blank one after each block, entities read.
  def from_html(html, block_separator: "\n\n")
    return "" if html.blank?
    page = Nokogiri::HTML5(html.to_s)
    HiddenCss.strip(page)
    page.css("head, style, script, noscript, template, title").remove
    page.css("a[href]").each do |link|
      href = link["href"].to_s.strip
      next unless href.match?(LINK_SCHEME)
      label = link.text.gsub(/\s+/, " ").strip
      if label.empty?
        link.content = href
      elsif !label.include?(href)
        link.content = "#{label} (#{href})"
      end
    end
    page.xpath("//text()").each { it.content = it.content.gsub(/\s+/, " ") unless it.ancestors("pre").any? }
    page.css("br").each { it.replace("\n") }
    page.css("pre").each do |pre|
      next if pre.ancestors("pre").any?
      pre.add_previous_sibling("\n\n")
      pre.add_next_sibling("\n\n")
    end
    page.css("p, div, li, tr, h1, h2, h3, h4, h5, h6, blockquote").each do |block|
      block.add_next_sibling(block_separator) unless block.text.strip.empty?
    end
    page.xpath("//text()").chunk { it.ancestors("pre").any? }.map do |pre, nodes|
      text = nodes.map(&:content).join
      pre ? text.gsub(/\r\n?/, "\n") : text.gsub(/[ \t]+/, " ").gsub(/ *\n */, "\n").gsub(/\n{3,}/, "\n\n")
    end.join.strip
  end

  def utf8(text) = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub

  # Best-effort readability filter (not a security boundary; nothing downstream
  # should rely on hidden text being gone — e.g. descendant combinators like
  # `p.x > span { display: none }` and off-screen positioning still pass through).
  # Removes text and elements hidden from view by HTML/CSS (display:none,
  # visibility:hidden, font-size:0, clipped zero width/height/max-width/max-height,
  # opacity:0, mso-hide:all, clip hiding, [hidden], transparent text, and text
  # matching its own, inherited, or default white background when no background
  # image is present on the node or an ancestor).
  class HiddenCss
    IGNORED_TAGS = %w[ head style script noscript template title ].to_set.freeze
    CLIPPING_OVERFLOW = %w[ hidden clip ].to_set.freeze
    NON_IMAGE_VALUES = %w[ none initial inherit unset revert ].to_set.freeze
    BACKGROUND_IMAGE_VALUE = /(?:url|linear-gradient|radial-gradient|conic-gradient|repeating-linear-gradient|repeating-radial-gradient|repeating-conic-gradient|image-set|image)\s*\(/i
    WHITE = [ 255, 255, 255 ].freeze
    ZERO_LENGTH = /\A[+-]?(?:0+(?:\.0+)?|\.0+)(?:[a-z]+|%)?\z/i
    ZERO_CLIP = /\Arect\(\s*0(?:[a-z]+|%)?(?:\s*,\s*|\s+)0(?:[a-z]+|%)?(?:\s*,\s*|\s+)0(?:[a-z]+|%)?(?:\s*,\s*|\s+)0(?:[a-z]+|%)?\s*\)\z/i

    NAMED_COLORS = {
      "aliceblue" => "#f0f8ff", "antiquewhite" => "#faebd7", "aqua" => "#00ffff", "aquamarine" => "#7fffd4",
      "azure" => "#f0ffff", "beige" => "#f5f5dc", "bisque" => "#ffe4c4", "black" => "#000000",
      "blanchedalmond" => "#ffebcd", "blue" => "#0000ff", "blueviolet" => "#8a2be2", "brown" => "#a52a2a",
      "burlywood" => "#deb887", "cadetblue" => "#5f9ea0", "chartreuse" => "#7fff00", "chocolate" => "#d2691e",
      "coral" => "#ff7f50", "cornflowerblue" => "#6495ed", "cornsilk" => "#fff8dc", "crimson" => "#dc143c",
      "cyan" => "#00ffff", "darkblue" => "#00008b", "darkcyan" => "#008b8b", "darkgoldenrod" => "#b8860b",
      "darkgray" => "#a9a9a9", "darkgreen" => "#006400", "darkgrey" => "#a9a9a9", "darkkhaki" => "#bdb76b",
      "darkmagenta" => "#8b008b", "darkolivegreen" => "#556b2f", "darkorange" => "#ff8c00", "darkorchid" => "#9932cc",
      "darkred" => "#8b0000", "darksalmon" => "#e9967a", "darkseagreen" => "#8fbc8f", "darkslateblue" => "#483d8b",
      "darkslategray" => "#2f4f4f", "darkslategrey" => "#2f4f4f", "darkturquoise" => "#00ced1", "darkviolet" => "#9400d3",
      "deeppink" => "#ff1493", "deepskyblue" => "#00bfff", "dimgray" => "#696969", "dimgrey" => "#696969",
      "dodgerblue" => "#1e90ff", "firebrick" => "#b22222", "floralwhite" => "#fffaf0", "forestgreen" => "#228b22",
      "fuchsia" => "#ff00ff", "gainsboro" => "#dcdcdc", "ghostwhite" => "#f8f8ff", "gold" => "#ffd700",
      "goldenrod" => "#daa520", "gray" => "#808080", "green" => "#008000", "greenyellow" => "#adff2f",
      "grey" => "#808080", "honeydew" => "#f0fff0", "hotpink" => "#ff69b4", "indianred" => "#cd5c5c",
      "indigo" => "#4b0082", "ivory" => "#fffff0", "khaki" => "#f0e68c", "lavender" => "#e6e6fa",
      "lavenderblush" => "#fff0f5", "lawngreen" => "#7cfc00", "lemonchiffon" => "#fffacd", "lightblue" => "#add8e6",
      "lightcoral" => "#f08080", "lightcyan" => "#e0ffff", "lightgoldenrodyellow" => "#fafad2", "lightgray" => "#d3d3d3",
      "lightgreen" => "#90ee90", "lightgrey" => "#d3d3d3", "lightpink" => "#ffb6c1", "lightsalmon" => "#ffa07a",
      "lightseagreen" => "#20b2aa", "lightskyblue" => "#87cefa", "lightslategray" => "#778899", "lightslategrey" => "#778899",
      "lightsteelblue" => "#b0c4de", "lightyellow" => "#ffffe0", "lime" => "#00ff00", "limegreen" => "#32cd32",
      "linen" => "#faf0e6", "magenta" => "#ff00ff", "maroon" => "#800000", "mediumaquamarine" => "#66cdaa",
      "mediumblue" => "#0000cd", "mediumorchid" => "#ba55d3", "mediumpurple" => "#9370db", "mediumseagreen" => "#3cb371",
      "mediumslateblue" => "#7b68ee", "mediumspringgreen" => "#00fa9a", "mediumturquoise" => "#48d1cc", "mediumvioletred" => "#c71585",
      "midnightblue" => "#191970", "mintcream" => "#f5fffa", "mistyrose" => "#ffe4e1", "moccasin" => "#ffe4b5",
      "navajowhite" => "#ffdead", "navy" => "#000080", "oldlace" => "#fdf5e6", "olive" => "#808000",
      "olivedrab" => "#6b8e23", "orange" => "#ffa500", "orangered" => "#ff4500", "orchid" => "#da70d6",
      "palegoldenrod" => "#eee8aa", "palegreen" => "#98fb98", "paleturquoise" => "#afeeee", "palevioletred" => "#db7093",
      "papayawhip" => "#ffefd5", "peachpuff" => "#ffdab9", "peru" => "#cd853f", "pink" => "#ffc0cb",
      "plum" => "#dda0dd", "powderblue" => "#b0e0e6", "purple" => "#800080", "rebeccapurple" => "#663399",
      "red" => "#ff0000", "rosybrown" => "#bc8f8f", "royalblue" => "#4169e1", "saddlebrown" => "#8b4513",
      "salmon" => "#fa8072", "sandybrown" => "#f4a460", "seagreen" => "#2e8b57", "seashell" => "#fff5ee",
      "sienna" => "#a0522d", "silver" => "#c0c0c0", "skyblue" => "#87ceeb", "slateblue" => "#6a5acd",
      "slategray" => "#708090", "slategrey" => "#708090", "snow" => "#fffafa", "springgreen" => "#00ff7f",
      "steelblue" => "#4682b4", "tan" => "#d2b48c", "teal" => "#008080", "thistle" => "#d8bfd8",
      "tomato" => "#ff6347", "turquoise" => "#40e0d0", "violet" => "#ee82ee", "wheat" => "#f5deb3",
      "white" => "#ffffff", "whitesmoke" => "#f5f5f5", "yellow" => "#ffff00", "yellowgreen" => "#9acd32"
    }.freeze

    Style = Data.define(:visibility_hidden, :font_size_zero, :color, :background, :background_image) do
      def hidden?
        visibility_hidden || font_size_zero || (color && (color[3] == 0.0 || (!background_image && color.first(3) == background)))
      end
    end

    def self.strip(document) = new(document).strip

    def initialize(document)
      @document = document
      @rules = parse_stylesheets(document)
    end

    def strip
      root = Style.new(visibility_hidden: false, font_size_zero: false, color: nil, background: WHITE, background_image: false)
      walk(@document, root)
    end

    private
      def walk(node, state)
        if node.text?
          node.remove if state.hidden?
          return
        end

        if node.element?
          tag = node.name.downcase
          return if IGNORED_TAGS.include?(tag)

          declarations = declarations_for(node, tag)
          if node.has_attribute?("hidden") || subtree_hidden?(declarations)
            node.remove
            return
          end

          child_state = derive_style(node, tag, declarations, state)
          node.children.to_a.each { walk(it, child_state) }
          node.remove if child_state.hidden? && node.children.none? { it.element? || (it.text? && it.text.match?(/\S/)) }
          return
        end

        node.children.to_a.each { walk(it, state) }
      end

      def subtree_hidden?(declarations)
        declarations["display"] == "none" ||
          declarations["mso-hide"] == "all" ||
          zero_length?(declarations["opacity"]) ||
          zero_box_hidden?(declarations) ||
          clip_hidden?(declarations)
      end

      def zero_box_hidden?(declarations)
        overflow = declarations["overflow"]
        x_clipped = CLIPPING_OVERFLOW.include?(declarations["overflow-x"] || overflow)
        y_clipped = CLIPPING_OVERFLOW.include?(declarations["overflow-y"] || overflow)
        (x_clipped && (zero_length?(declarations["width"]) || zero_length?(declarations["max-width"]))) ||
          (y_clipped && (zero_length?(declarations["height"]) || zero_length?(declarations["max-height"])))
      end

      def background_image?(declarations, node)
        return true if node["background"].present?
        if (bg_image = declarations["background-image"]).present?
          return !NON_IMAGE_VALUES.include?(bg_image)
        end
        declarations["background"].to_s.match?(BACKGROUND_IMAGE_VALUE)
      end

      def clip_hidden?(declarations)
        clip = declarations["clip"]
        return true if clip&.match?(ZERO_CLIP)
        declarations["clip-path"]&.match?(/\Ainset\(\s*(?:50|100)%/i) || false
      end

      def derive_style(node, tag, declarations, parent)
        visibility_hidden = case declarations["visibility"]
        when "hidden", "collapse" then true
        when "visible" then false
        else parent.visibility_hidden
        end

        font_size_zero = if declarations.key?("font-size")
          zero_length?(declarations["font-size"])
        else
          parent.font_size_zero
        end

        background = parent.background
        bg_color = parse_html_color(node["bgcolor"]) if node["bgcolor"].present?
        bg_color = extract_background_color(declarations["background"]) || bg_color if declarations.key?("background")
        bg_color = parse_color(declarations["background-color"]) || bg_color if declarations.key?("background-color")
        background = bg_color.first(3) if bg_color && bg_color[3] > 0.0
        background_image = parent.background_image || background_image?(declarations, node)

        color = parent.color
        font_color = parse_html_color(node["color"]) if tag == "font" && node["color"].present?
        css_color = parse_color(declarations["color"]) if declarations.key?("color")
        color = css_color || font_color || color

        Style.new(visibility_hidden:, font_size_zero:, color:, background:, background_image:)
      end

      def declarations_for(node, tag)
        merged = {}
        important = {}
        classes = node["class"].to_s.downcase.split
        id = node["id"].to_s

        @rules.each do |selector, props|
          next unless selector_matches?(selector, tag, id, classes)
          apply_declarations(props, merged, important)
        end

        if (inline = node["style"]).present?
          apply_declarations(parse_declarations(inline), merged, important)
        end

        merged
      end

      def apply_declarations(props, merged, important)
        props.each do |name, (value, is_important)|
          next if important[name] && !is_important
          merged[name] = value
          important[name] = true if is_important
        end
      end

      def parse_stylesheets(document)
        rules = []
        document.css("style").each do |style|
          css = strip_at_rules(style.text.gsub(%r{/\*.*?\*/}m, ""))
          css.scan(/([^{}]+)\{([^{}]*)\}/m) do |selectors, body|
            props = parse_declarations(body)
            next if props.empty?
            selectors.split(",").each do |raw|
              selector = raw.strip.downcase
              rules << [ selector, props ] if selector.match?(/\A[a-z0-9_-]*(?:\.[a-z0-9_-]+|#[a-z0-9_-]+)*\z/) && selector.present?
            end
          end
        end
        rules
      end

      # Drops conditional blocks such as @media and @supports so responsive rules
      # (e.g. hiding desktop columns on narrow screens) do not strip visible text.
      def strip_at_rules(css)
        out = +""
        i = 0
        len = css.length
        while i < len
          if css[i] == "@"
            brace = css.index("{", i)
            semi = css.index(";", i)
            if semi && (!brace || semi < brace)
              i = semi + 1
            elsif brace
              depth = 1
              i = brace + 1
              while i < len && depth > 0
                depth += 1 if css[i] == "{"
                depth -= 1 if css[i] == "}"
                i += 1
              end
            else
              break
            end
          else
            out << css[i]
            i += 1
          end
        end
        out
      end

      def selector_matches?(selector, tag, id, classes)
        parts = selector.scan(/\A([a-z0-9_-]+)|([.#][a-z0-9_-]+)/).flatten.compact
        return false if parts.empty?
        parts.all? do |part|
          if part.start_with?(".") then classes.include?(part.delete_prefix("."))
          elsif part.start_with?("#") then id.downcase == part.delete_prefix("#")
          else tag == part
          end
        end
      end

      def parse_declarations(text)
        cleaned = text.to_s.gsub(%r{/\*.*?\*/}m, "")
        props = []
        cleaned.split(";").each do |entry|
          name, value = entry.split(":", 2)
          next unless name && value
          prop = name.strip.downcase
          val = value.strip
          next if prop.empty? || val.empty?
          is_important = !val.sub!(/\s*!important\s*\z/i, "").nil?
          props << [ prop, [ val.strip.downcase, is_important ] ]
        end
        props
      end

      def zero_length?(value)
        value.present? && value.match?(ZERO_LENGTH)
      end

      def extract_background_color(value)
        return nil if value.blank?
        value.scan(/rgba?\([^)]*\)|hsla?\([^)]*\)|\S+/i).each do |token|
          parsed = parse_color(token)
          return parsed if parsed
        end
        nil
      end

      def parse_html_color(value)
        raw = value.to_s.strip
        raw = "##{raw}" if raw.match?(/\A(?:\h{3}|\h{6})\z/)
        parse_color(raw)
      end

      def parse_color(value)
        return nil if value.blank?
        raw = value.strip.downcase
        return [ 0, 0, 0, 0.0 ] if raw == "transparent"
        raw = NAMED_COLORS[raw] if NAMED_COLORS.key?(raw)

        if raw.start_with?("#")
          parse_hex(raw)
        elsif raw.start_with?("rgb")
          parse_rgb(raw)
        elsif raw.start_with?("hsl")
          parse_hsl(raw)
        end
      end

      def parse_hex(raw)
        hex = raw.delete_prefix("#")
        case hex.length
        when 3
          return unless hex.match?(/\A\h{3}\z/)
          [ hex[0].to_i(16) * 17, hex[1].to_i(16) * 17, hex[2].to_i(16) * 17, 1.0 ]
        when 4
          return unless hex.match?(/\A\h{4}\z/)
          [ hex[0].to_i(16) * 17, hex[1].to_i(16) * 17, hex[2].to_i(16) * 17, (hex[3].to_i(16) * 17) / 255.0 ]
        when 6
          return unless hex.match?(/\A\h{6}\z/)
          [ hex[0, 2].to_i(16), hex[2, 2].to_i(16), hex[4, 2].to_i(16), 1.0 ]
        when 8
          return unless hex.match?(/\A\h{8}\z/)
          [ hex[0, 2].to_i(16), hex[2, 2].to_i(16), hex[4, 2].to_i(16), hex[6, 2].to_i(16) / 255.0 ]
        end
      end

      def parse_rgb(raw)
        match = raw.match(/\Argba?\(\s*([^)]+?)\s*\)\z/) or return
        parts = match[1].tr("/", ",").split(/[\s,]+/).reject(&:empty?)
        return unless parts.length == 3 || parts.length == 4
        channels = parts.first(3).map { parse_channel(it) }
        return if channels.any?(&:nil?)
        alpha = parts[3] ? parse_alpha(parts[3]) : 1.0
        return if alpha.nil?
        [ *channels, alpha ]
      end

      def parse_hsl(raw)
        match = raw.match(/\Ahsla?\(\s*([^)]+?)\s*\)\z/) or return
        parts = match[1].tr("/", ",").split(/[\s,]+/).reject(&:empty?)
        return unless parts.length == 3 || parts.length == 4
        return unless parts[0].match?(/\A[+-]?\d+(?:\.\d+)?(?:deg)?\z/) && parts[1].end_with?("%") && parts[2].end_with?("%")
        h = (parts[0].to_f % 360.0) / 360.0
        s = parts[1].to_f.clamp(0.0, 100.0) / 100.0
        l = parts[2].to_f.clamp(0.0, 100.0) / 100.0
        alpha = parts[3] ? parse_alpha(parts[3]) : 1.0
        return if alpha.nil?
        [ *hsl_to_rgb(h, s, l), alpha ]
      end

      def parse_channel(token)
        if token.match?(/\A[+-]?\d+(?:\.\d+)?%\z/)
          (token.to_f.clamp(0.0, 100.0) * 2.55).round
        elsif token.match?(/\A[+-]?\d+(?:\.\d+)?\z/)
          token.to_f.round.clamp(0, 255)
        end
      end

      def parse_alpha(token)
        if token.match?(/\A[+-]?(?:\d+(?:\.\d+)?|\.\d+)%\z/)
          token.to_f.clamp(0.0, 100.0) / 100.0
        elsif token.match?(/\A[+-]?(?:\d+(?:\.\d+)?|\.\d+)\z/)
          token.to_f.clamp(0.0, 1.0)
        end
      end

      def hsl_to_rgb(h, s, l)
        return [ (l * 255).round ] * 3 if s == 0.0
        q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        p = 2.0 * l - q
        [ h + 1.0 / 3, h, h - 1.0 / 3 ].map do |t|
          t += 1.0 if t < 0.0
          t -= 1.0 if t > 1.0
          c = if t < 1.0 / 6 then p + (q - p) * 6.0 * t
          elsif t < 0.5 then q
          elsif t < 2.0 / 3 then p + (q - p) * (2.0 / 3 - t) * 6.0
          else p
          end
          (c * 255).round.clamp(0, 255)
        end
      end
  end
end
