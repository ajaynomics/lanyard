require "test_helper"

# Net::HTTP quietly sends an idempotent request (GET, PUT, DELETE) a second time
# after a read timeout: its max_retries defaults to 1. A hidden second try
# doubles every wait on a slow server, as it did on the sidecar's sync
# (GlitchTip 2523-2525), and can repeat a write. Every connection the app opens
# says max_retries 0, where it is made, and always (never "0 if ...").
class NetHttpRetriesTest < ActiveSupport::TestCase
  OPENS = /Net::HTTP\.(start|new)\(|UnixHTTP\.new\(/
  SAYS_NONE = /max_retries(:\s*|\s*=\s*)0\b(?!\s+(if|unless)\b)/
  # Fixed in the next two PRs (kept apart for size); each takes its files off this list.
  PENDING = %w[
    lib/durable_assistants/bluebubbles.rb lib/durable_assistants/github.rb
    lib/durable_assistants/keyed_request.rb lib/durable_assistants/link.rb lib/durable_assistants/live.rb
    lib/durable_assistants/telegram.rb lib/durable_assistants/voipms.rb
  ].freeze

  test "every Net::HTTP connection in app and lib turns off the hidden retry" do
    unsaid = Dir[Rails.root.join("{app,lib}/**/*.rb")].sort.flat_map do |file|
      lines = File.readlines(file)
      lines.each_index.filter_map do |index|
        next unless lines[index].match?(OPENS)
        # The call and the few lines that set the connection up after it.
        path = Pathname(file).relative_path_from(Rails.root).to_s
        "#{path}:#{index + 1}" unless lines[index, 8].join.match?(SAYS_NONE) || PENDING.include?(path)
      end
    end

    assert_empty unsaid, "these open a connection that retries an idempotent request after a timeout"
  end

  test "a file on the pending list still has a connection to fix" do
    fixed = PENDING.reject { |path| Rails.root.join(path).read.match?(OPENS) && !Rails.root.join(path).read.match?(SAYS_NONE) }
    assert_empty fixed, "take these off PENDING"
  end
end
