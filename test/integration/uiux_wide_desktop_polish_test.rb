require "test_helper"

# A wide desktop: the thread's header
# spans the pane, with a hairline under it; scrollbars are thin and in the
# theme's grey; the composer's edge in dark is softer, but a field's edge still
# passes WCAG 1.4.11's 3:1 on the ground it sits on.
class UiuxWideDesktopPolishTest < ActionDispatch::IntegrationTest
  def css(name) = Rails.application.assets.load_path.find(name).content

  test "on a desktop the thread's header spans the pane, a hairline under it, drawn once" do
    layout = css("layout.css")
    header = layout[/^  \.chat__header \{[^}]*\}/]
    assert header, "the thread header's own rule"
    assert_no_match(/max-width: var\(--measure\)/, header, "no cap: the buttons sit at the pane's edge, not mid-screen")

    desktop = layout[/@media \(min-width: 960px\) \{\s*\.chat__header \{[^}]*\}/]
    assert desktop, "a desktop rule for the header"
    assert_match(/border-bottom: 1px solid var\(--border\)/, desktop)
    assert_match(/animation-name: lift-soft/, desktop, "its lift adds only the shadow, so the line isn't drawn twice")
    assert_match(/@keyframes lift-soft \{[^}]*\}[^}]*\}/, layout)
    assert_no_match(/lift-soft \{.*?0 1px 0/m, layout[/@keyframes lift-soft.*$/])

    assert_match(/\[data-native-app\] \.chat__header \{[^}]*border-bottom: 0/, css("native.css"),
      "the phone app's bar draws its own hairline")
  end

  test "scrollbars are thin and in the theme's grey" do
    base = css("base.css")
    assert_match(/^\s*\* \{ scrollbar-width: thin; \}/, base)
    assert_match(/^\s*html \{[^}]*scrollbar-color: color-mix\(in oklch, var\(--muted-foreground\) \d+%, transparent\) transparent;/, base)
  end

  test "in dark the composer's edge is softer than a field's, and still 3:1 on the ground" do
    dark = css("tokens.css")[/@media \(prefers-color-scheme: dark\) \{.*?\n\}/m]
    composer = css("layout.css")[/@media \(prefers-color-scheme: dark\) \{[^}]*\.composer \{[^}]*\}/]
    assert composer, "the composer's own dark edge, beside its rule (tokens.css is a guarded path)"
    edge = oklch(composer, "--composer-edge")
    input = oklch(dark, "--input")
    background = oklch(dark, "--background")

    assert_operator edge.first, :<, input.first, "softer than a field's edge"
    assert_operator contrast(edge, background), :>=, 3.0, "WCAG 1.4.11 on the ground"
    assert_match(/\.composer \{[^}]*border: 1px solid var\(--composer-edge, var\(--input\)\)/, css("layout.css"))
  end

  # acn.test wears the paperwork look (APP__PAPERWORK_LOOK), whose dark ground is lighter: the softer edge
  # would be 2.59:1 there, so it keeps a field's edge, 3.38:1.
  test "in dark the paperwork look keeps a field's edge, and that is 3:1 on its own ground" do
    tokens = css("tokens.css")
    paperwork = tokens[/:root\.paperwork:not\(:where\(:has\(meta\[name=color-scheme\]\[content=light\]\)\)\) \{[^}]*\}/]
    assert paperwork, "the paperwork look's dark tokens"
    assert_no_match(/--input:/, paperwork, "it sets no --input of its own: the plain dark one is its edge")
    composer = css("layout.css")[/@media \(prefers-color-scheme: dark\) \{\s*([^{]*)\.composer \{ --composer-edge/, 1]
    assert composer, "the composer's dark edge rule"
    assert_includes composer, ":not(.paperwork)", "the softer edge leaves the paperwork look alone"

    input = oklch(tokens[/@media \(prefers-color-scheme: dark\) \{.*?\n\}/m], "--input")
    ground = paperwork[/--background: #(\h{6});/, 1] or flunk "the paperwork look's dark --background"
    assert_operator contrast(input, hex(ground)), :>=, 3.0, "WCAG 1.4.11 on the paperwork look's dark ground"
  end

  private
    def oklch(block, name)
      block[/#{Regexp.escape(name)}: oklch\(([\d.]+) ([\d.]+) ([\d.]+)\);/] or flunk "#{name} in the dark rules"
      [ $1, $2, $3 ].map(&:to_f)
    end

    # A #rrggbb colour as OKLCH (linear sRGB, then Björn Ottosson's matrices), so one luminance serves both.
    def hex(rgb)
      linear = rgb.scan(/../).map { it.to_i(16) / 255.0 }.map { it <= 0.04045 ? it / 12.92 : ((it + 0.055) / 1.055)**2.4 }
      lms = [ [ 0.4122214708, 0.5363325363, 0.0514459929 ], [ 0.2119034982, 0.6806995451, 0.1073969566 ], [ 0.0883024619, 0.2817188376, 0.6299787005 ] ]
        .map { |row| row.zip(linear).sum { |k, v| k * v }**(1.0 / 3) }
      l = 0.2104542553 * lms[0] + 0.7936177850 * lms[1] - 0.0040720468 * lms[2]
      a = 1.9779984951 * lms[0] - 2.4285922050 * lms[1] + 0.4505937099 * lms[2]
      b = 0.0259040371 * lms[0] + 0.7827717662 * lms[1] - 0.8086757660 * lms[2]
      [ l, Math.hypot(a, b), Math.atan2(b, a) * 180 / Math::PI ]
    end

    # OKLCH to WCAG relative luminance, through linear sRGB (Björn Ottosson's matrices).
    def luminance((l, c, h))
      a, b = c * Math.cos(h * Math::PI / 180), c * Math.sin(h * Math::PI / 180)
      lms = [ l + 0.3963377774 * a + 0.2158037573 * b, l - 0.1055613458 * a - 0.0638541728 * b, l - 0.0894841775 * a - 1.2914855480 * b ].map { it**3 }
      rgb = [ [ 4.0767416621, -3.3077115913, 0.2309699292 ], [ -1.2684380046, 2.6097574011, -0.3413193965 ], [ -0.0041960863, -0.7034186147, 1.7076147010 ] ]
        .map { |row| row.zip(lms).sum { |k, v| k * v }.clamp(0.0, 1.0) }
      [ 0.2126, 0.7152, 0.0722 ].zip(rgb).sum { |k, v| k * v }
    end

    def contrast(one, other)
      lighter, darker = [ luminance(one), luminance(other) ].sort.reverse
      (lighter + 0.05) / (darker + 0.05)
    end
end
