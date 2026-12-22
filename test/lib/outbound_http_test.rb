require "test_helper"

# Every outbound HTTP call in lib/ names its own timeouts. Net::HTTP's one-line helpers (post_form, get, get_response,
# post) take none: they wait Net::HTTP's 60 s defaults rather than the module's TIMEOUT, and with no proxy argument
# they follow an ambient HTTP(S)_PROXY, which would carry a refresh token or client secret through it. Google.refresh
# and Clio.token used post_form (hidden-gate sweep, slice 1 #2).
class OutboundHttpTest < ActiveSupport::TestCase
  test "lib/ never uses Net::HTTP's one-line helpers, and every Net::HTTP.start names an open timeout" do
    found = Rails.root.glob("lib/**/*.rb").sort.flat_map do |path|
      source, file = path.read, path.relative_path_from(Rails.root).to_s
      line = ->(offset) { "#{file}:#{source[0...offset].count("\n") + 1}" }
      helpers = source.enum_for(:scan, /Net::HTTP\.(post_form|get_response|get|post)\b/).map { "#{line.(Regexp.last_match.begin(0))} #{Regexp.last_match[0]}" }
      starts = source.enum_for(:scan, /Net::HTTP\.start\(/).filter_map do
        opened = Regexp.last_match
        "#{line.(opened.begin(0))} Net::HTTP.start without open_timeout:" unless arguments(source, opened.end(0)).include?("open_timeout:")
      end
      helpers + starts
    end

    assert_empty found
    assert_includes Rails.root.join("lib/durable_assistants/google.rb").read, "Net::HTTP.start(", "the scan has stopped seeing Net::HTTP.start"
  end

  # A proxy address left out is :ENV, so an ambient http_proxy would carry the request and its bearer, key or
  # phone number through that proxy: every Net::HTTP.start and Net::HTTP.new passes nil (call_trigger_test and
  # caldav_path_test show one of each failing without it).
  test "every Net::HTTP.start and Net::HTTP.new in app/ and lib/ passes nil as the proxy address" do
    calls = Rails.root.glob("{app,lib}/**/*.rb").sort.flat_map do |path|
      file = path.relative_path_from(Rails.root).to_s
      net_http_calls(Prism.parse(path.read).value).map { [ "#{file}:#{it.location.start_line}", it.arguments&.arguments&.[](2) ] }
    end

    assert_operator calls.size, :>=, 28, "the scan has stopped seeing Net::HTTP.start and Net::HTTP.new"
    assert_empty calls.reject { |_, proxy| proxy.is_a?(Prism::NilNode) }.map(&:first)
  end

  private
    def net_http_calls(node)
      found = node.is_a?(Prism::CallNode) && node.name.in?(%i[ start new ]) && node.receiver&.slice == "Net::HTTP" ? [ node ] : []
      found + node.compact_child_nodes.flat_map { net_http_calls(it) }
    end

    # The text inside the parentheses that open at `from`.
    def arguments(source, from)
      depth, at = 1, from
      while depth.positive? && at < source.size
        depth += { "(" => 1, ")" => -1 }.fetch(source[at], 0)
        at += 1
      end
      source[from...at]
    end
end
