require "test_helper"
require "open3"
require "fileutils"
require "rbconfig"
require "tmpdir"

# bin/gitleaks-check run for real in a scratch repository against the pinned
# gitleaks binary. Verifies offline resolution, binary SHA-256 pinning,
# redacted reporting, unknown-base refusal, and config/ci.rb range selection.
class GitleaksCheckTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/gitleaks-check")

  setup do
    @repo = Dir.mktmpdir("gitleaks-check")
    git "init", "-q", "-b", "main"
    commit "README", "A repository.\n"
    @base = git("rev-parse", "HEAD").strip
    commit "settings.txt", "nothing here\n"

    @fake_bin = File.join(@repo, "fake-gitleaks")
    File.write(@fake_bin, <<~RUBY)
      #!/usr/bin/env ruby
      idx = ARGV.index("--report-path")
      File.write(ARGV[idx + 1], "[]") if idx
      exit 0
    RUBY
    FileUtils.chmod(0o755, @fake_bin)
  end

  teardown { FileUtils.remove_entry(@repo) }

  test "a clean change passes with pinned gitleaks" do
    output, status = check(@base)

    assert status.success?, output
    assert_match(/no secrets/i, output)
  end

  test "a finding fails the step, naming its rule, file, line and commit, never what matched" do
    fake_key = synthetic_pat
    before = git("rev-parse", "HEAD").strip
    sha = commit("leak.txt", "token = #{fake_key}\n")

    output, status = check(before)

    assert_not status.success?, output
    assert_includes output, "github-pat leak.txt:1 (commit #{sha[0, 8]})"
    assert_no_match(/#{Regexp.escape(fake_key)}/, output)
  end

  test "a secret inside a test file is still flagged under .gitleaks.toml" do
    fake_key = synthetic_pat
    before = git("rev-parse", "HEAD").strip
    sha = commit("test/fixture_leak.txt", "token = #{fake_key}\n")

    output, status = check(before)

    assert_not status.success?, output
    assert_includes output, "github-pat test/fixture_leak.txt:1 (commit #{sha[0, 8]})"
    assert_no_match(/#{Regexp.escape(fake_key)}/, output)
  end

  test "an unpinned or tampered gitleaks binary is refused via arg, env and PATH" do
    out_arg, st_arg = check(@base, @fake_bin)
    assert_not st_arg.success?, out_arg
    assert_match(/checksum mismatch/i, out_arg)

    out_env, st_env = check(@base, env: { "GITLEAKS_BIN" => @fake_bin })
    assert_not st_env.success?, out_env
    assert_match(/checksum mismatch/i, out_env)

    fake_path = File.join(@repo, "fake-path")
    FileUtils.mkdir_p(fake_path)
    File.symlink(which("git"), File.join(fake_path, "git"))
    FileUtils.cp(@fake_bin, File.join(fake_path, "gitleaks"))
    FileUtils.chmod(0o755, File.join(fake_path, "gitleaks"))

    out_path, st_path = Open3.capture2e(
      { "GITLEAKS_BIN" => "", "PATH" => fake_path },
      RbConfig.ruby, SCRIPT.to_s, @base, chdir: @repo
    )
    assert_not st_path.success?, out_path
    assert_match(/checksum mismatch/i, out_path)
  end

  test "a missing gitleaks fails loudly without downloading or skipping" do
    missing = File.join(@repo, "no-such-gitleaks")

    out_arg, st_arg = check(@base, missing)
    assert_not st_arg.success?, out_arg
    assert_no_match(/\bskip/i, out_arg)

    out_env, st_env = check(@base, env: { "GITLEAKS_BIN" => missing })
    assert_not st_env.success?, out_env
    assert_no_match(/\bskip/i, out_env)

    git_only = File.join(@repo, "git-only")
    FileUtils.mkdir_p(git_only)
    File.symlink(which("git"), File.join(git_only, "git"))
    File.write(File.join(git_only, "curl"), "#!/bin/sh\necho UNEXPECTED_DOWNLOAD >&2\nexit 99\n")
    FileUtils.chmod(0o755, File.join(git_only, "curl"))

    out_path, st_path = Open3.capture2e(
      { "GITLEAKS_BIN" => "", "PATH" => git_only },
      RbConfig.ruby, SCRIPT.to_s, @base, chdir: @repo
    )
    assert_not st_path.success?, out_path
    assert_match(/not found/i, out_path)
    assert_no_match(/UNEXPECTED_DOWNLOAD/, out_path)
  end

  test "an unknown base commit fails loudly" do
    output, status = check("deadbeefdeadbeef")

    assert_not status.success?, output
    assert_match(/unknown base commit/i, output)
  end

  test "config/ci.rb defaults gitleaks to the merge-base with origin/main so every branch commit is scanned" do
    git "update-ref", "refs/remotes/origin/main", @base
    commit "second.txt", "second commit\n"

    assert_equal "bin/gitleaks-check #{@base}", ci_gitleaks_command
  end

  test "config/ci.rb honors CI_CHANGED_FROM when set" do
    git "update-ref", "refs/remotes/origin/main", @base
    commit "second.txt", "second commit\n"

    assert_equal "bin/gitleaks-check deadbeef", ci_gitleaks_command("CI_CHANGED_FROM" => "deadbeef")
  end

  test "config/ci.rb fails the gitleaks step loudly when CI_CHANGED_FROM is unset and no usable merge-base exists" do
    argv = ci_gitleaks_argv
    out, status = Open3.capture2e(*argv, chdir: @repo)
    assert_not status.success?, "expected failure when origin/main is absent, got:\n#{out}"
    assert_includes out, "gitleaks-check: no base commit"

    head = git("rev-parse", "HEAD").strip
    git "update-ref", "refs/remotes/origin/main", head
    argv = ci_gitleaks_argv
    out, status = Open3.capture2e(*argv, chdir: @repo)
    assert_not status.success?, "expected failure when HEAD equals origin/main, got:\n#{out}"
    assert_includes out, "gitleaks-check: no base commit"
  end

  private
    def synthetic_pat
      [ "ghp_", "A1b2C3d4E5f6G7h8I9j0", "K1l2M3n4O5p6Q7r8" ].join
    end

    def which(name)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        candidate = File.join(dir, name)
        return candidate if File.file?(candidate) && File.executable?(candidate)
      end
      raise "#{name} not found in PATH"
    end

    def check(base, gitleaks = nil, env: {})
      args = [ SCRIPT.to_s, base ]
      args << gitleaks if gitleaks
      Open3.capture2e(env, *args, chdir: @repo)
    end

    def ci_gitleaks_command(env = {}) = ci_gitleaks_argv(env).join(" ")

    def ci_gitleaks_argv(env = {})
      script = <<~RUBY
        require "json"
        class CI
          def self.run(&block)
            new.instance_eval(&block)
          end

          def group(*, &block) = instance_eval(&block)

          def step(title, *command)
            puts JSON.generate(command) if title == "Security: Secrets in this change"
          end
        end

        load(#{Rails.root.join("config/ci.rb").to_s.inspect})
      RUBY
      out, status = Open3.capture2e({ "CI_CHANGED_FROM" => nil }.merge(env), RbConfig.ruby, "-e", script, chdir: @repo)
      raise out unless status.success?
      JSON.parse(out.strip)
    end

    def git(*args)
      out, status = Open3.capture2e("git", "-c", "user.name=Test", "-c", "user.email=test@example.com", *args, chdir: @repo)
      raise out unless status.success?
      out
    end

    def commit(path, content)
      full = File.join(@repo, path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, content)
      git "add", path
      git "commit", "-q", "-m", "Add #{path}"
      git("rev-parse", "HEAD").strip
    end
end
