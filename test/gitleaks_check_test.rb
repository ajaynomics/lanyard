require "test_helper"
require "open3"
require "fileutils"
require "tmpdir"

# bin/gitleaks-check run for real in a scratch repository, against a stub
# gitleaks that records how it was called and writes the report a real one
# would. What CI sees: which commits are scanned, under which rules, and that
# a finding fails the step naming its rule and file but never what matched.
class GitleaksCheckTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/gitleaks-check")

  setup do
    @repo = Dir.mktmpdir("gitleaks-check")
    git "init", "-q", "-b", "main"
    commit "README", "A repository.\n"
    @base = git("rev-parse", "HEAD").strip
    commit "settings.txt", "nothing here\n"

    @gitleaks = File.join(@repo, "stub-gitleaks")
    File.write(@gitleaks, <<~RUBY)
      #!/usr/bin/env ruby
      require "json"
      File.write(File.join(__dir__, "args"), ARGV.join("\\n"))
      report = ARGV[ARGV.index("--report-path") + 1]
      findings = File.exist?(File.join(__dir__, "findings.json")) ? JSON.parse(File.read(File.join(__dir__, "findings.json"))) : []
      File.write(report, JSON.generate(findings))
      # As gitleaks does: findings exit with --exit-code's value, 1 by default.
      code = ARGV.find { it.start_with?("--exit-code=") }&.delete_prefix("--exit-code=")&.to_i || 1
      exit(findings.any? ? code : 0)
    RUBY
    FileUtils.chmod(0o755, @gitleaks)
  end

  teardown { FileUtils.remove_entry(@repo) }

  test "a change with nothing found passes, scanning only its own commits under the app's rules, redacted" do
    output, status = check

    assert status.success?, output
    args = File.read(File.join(@repo, "args")).split("\n")
    assert_equal "git", args.first
    assert_includes args, "--log-opts=#{@base}..HEAD"
    assert_includes args, "--redact=100"
    assert_equal Rails.root.join(".gitleaks.toml").to_s, args[args.index("--config") + 1]
    assert_match(/no secrets/i, output)
  end

  test "a finding fails the step, naming its rule, file, line and commit, never what matched" do
    File.write(File.join(@repo, "findings.json"), JSON.generate([
      { "RuleID" => "generic-api-key", "File" => "settings.txt", "StartLine" => 3, "Commit" => "abcdef1234567890",
        "Secret" => "made-up-leaked-value", "Match" => "key = made-up-leaked-value", "Line" => "key = made-up-leaked-value" }
    ]))

    output, status = check

    assert_not status.success?
    assert_includes output, "generic-api-key settings.txt:3 (commit abcdef12)"
    assert_no_match(/made-up-leaked-value/, output)
  end

  test "a gitleaks that cannot run fails the step" do
    File.write(@gitleaks, "#!/bin/sh\nexit 2\n")

    output, status = check

    assert_not status.success?, output
  end

  test "gitleaks is pinned by version and by each platform's checksum" do
    script = SCRIPT.read

    assert_match(/^VERSION = "\d+\.\d+\.\d+"$/, script)
    assert_match(/"x86_64" => "\h{64}"/, script)
    assert_match(/"aarch64" => "\h{64}"/, script)
  end

  test "the allowlist extends gitleaks's own rules and allows only named values" do
    rules = Rails.root.join(".gitleaks.toml").read

    assert_match(/^\[extend\]\s*\nuseDefault = true$/, rules)
    assert_no_match(/^\s*paths\s*=/, rules, "no whole file or folder is allowed")
  end

  test "bin/ci runs it on a pull request's commits" do
    assert_match(/step "Security: Secrets in this change", "bin\/gitleaks-check #\{/, Rails.root.join("config/ci.rb").read)
  end

  private
    def check
      Open3.capture2e(SCRIPT.to_s, @base, @gitleaks, chdir: @repo)
    end

    def git(*args)
      out, status = Open3.capture2e("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", *args, chdir: @repo)
      raise out unless status.success?
      out
    end

    def commit(path, content)
      File.write(File.join(@repo, path), content)
      git "add", path
      git "commit", "-q", "-m", "Add #{path}"
    end
end
