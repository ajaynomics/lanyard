require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"

# bin/build, which builds and checks both Core images for a commit on main,
# and bin/push, which checks them again and pushes them (docs/deployments.md).
# The two can run on different machines, so each refuses a commit that is not
# on main or images that fail bin/check-core-images. The registry is the
# operator's to name, in CORE_IMAGE: no install's host is written in either.
class BinBuildTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def test_push_needs_core_image
    output, status = Open3.capture2e({ "CORE_IMAGE" => nil, "PATH" => "/nonexistent" }, "/bin/sh", File.join(ROOT, "bin/push"), "0" * 40)

    refute status.success?
    assert_match "set CORE_IMAGE to <registry>/<owner>/durable-assistants", output
  end

  def test_push_refuses_a_commit_that_is_not_on_main
    output, status, sha = run_bin_build(<<~'SH', "bin/push", off_main: true)
      #!/bin/sh
      case "$1" in
        push) echo "unexpected docker push" >&2; exit 1 ;;
        *) exit 0 ;;
      esac
    SH

    refute status.success?, "expected bin/push to refuse an off-main commit, output was:\n#{output}"
    assert_includes output, "#{sha} is not on origin/main"
    refute_includes output, "unexpected docker push"
  end

  def test_push_refuses_images_that_fail_the_image_check
    output, status, = run_bin_build(<<~'SH', "bin/push", check_exit: 1)
      #!/bin/sh
      case "$1" in
        push) echo "unexpected docker push" >&2; exit 1 ;;
        *) exit 0 ;;
      esac
    SH

    refute status.success?, "expected bin/push to refuse images that fail bin/check-core-images, output was:\n#{output}"
    refute_includes output, "unexpected docker push"
  end

  def test_build_only_builds_and_checks_and_never_pushes
    output, status, sha = run_bin_build(<<~'SH')
      #!/bin/sh
      case "$1" in
        build) exit 0 ;;
        *) echo "unexpected docker $1" >&2; exit 1 ;;
      esac
    SH

    assert status.success?, "expected bin/build to succeed without docker push or inspect:\n#{output}"
    assert_includes output, "registry.example/acme/durable-assistants:#{sha}"
    refute_includes output, "@sha256:"
  end

  def test_without_core_image_it_stops_before_fetching_or_building_anything
    output, status = Open3.capture2e({ "CORE_IMAGE" => nil, "PATH" => "/nonexistent" }, "/bin/sh", File.join(ROOT, "bin/build"), "0" * 40)

    refute status.success?
    assert_match "set CORE_IMAGE to <registry>/<owner>/durable-assistants", output
  end

  def test_prints_image_tags_and_digests_when_docker_inspect_succeeds
    output, status, sha = run_bin_build(<<~'SH', "bin/push")
      #!/bin/sh
      case "$1" in
        inspect)
          target="$4"
          printf '%s\n' "${target%:*}@sha256:abcdef123456"
          ;;
        build|push) exit 0 ;;
        *) exit 1 ;;
      esac
    SH

    assert status.success?, "expected bin/push to succeed:\n#{output}"
    assert_includes output, "registry.example/acme/durable-assistants:#{sha}@sha256:abcdef123456"
    assert_includes output, "registry.example/acme/durable-assistants-agent:#{sha}@sha256:abcdef123456"
  end

  def test_fails_when_docker_inspect_fails
    output, status, = run_bin_build(<<~'SH', "bin/push")
      #!/bin/sh
      case "$1" in
        inspect) echo "docker inspect failed" >&2; exit 1 ;;
        build|push) exit 0 ;;
        *) exit 1 ;;
      esac
    SH

    refute status.success?, "expected bin/push to fail when docker inspect fails, output was:\n#{output}"
    refute_match(/@\s*\z/, output)
  end

  def test_fails_when_docker_inspect_returns_no_matching_digest
    output, status, sha = run_bin_build(<<~'SH', "bin/push")
      #!/bin/sh
      case "$1" in
        inspect)
          printf '%s\n' "other.example/other@sha256:abcdef123456"
          ;;
        build|push) exit 0 ;;
        *) exit 1 ;;
      esac
    SH

    refute status.success?, "expected bin/push to fail when digest is empty, output was:\n#{output}"
    assert_match(/no .*@ digest for #{sha}/, output)
    refute_match(/@\s*\z/, output)
  end

  def test_names_no_registry_host_of_its_own
    refute_match(/\d+\.\d+\.\d+\.\d+:\d+|localhost:\d+/, File.read(File.join(ROOT, "bin/build")))
  end

  private
    def run_bin_build(docker_script, script = "bin/build", off_main: false, check_exit: 0)
      Dir.mktmpdir do |dir|
        origin = File.join(dir, "origin.git")
        repo = File.join(dir, "repo")
        bin = File.join(dir, "bin")
        FileUtils.mkdir_p([ origin, repo, bin ])

        git(origin, "init", "--bare")
        git(repo, "init", "-b", "main")
        git(repo, "config", "user.name", "Test")
        git(repo, "config", "user.email", "test@example.com")
        FileUtils.mkdir_p(File.join(repo, "bin"))
        File.write(File.join(repo, "bin/check-core-images"), "#!/bin/sh\nexit #{check_exit}\n")
        File.chmod(0o755, File.join(repo, "bin/check-core-images"))
        git(repo, "add", "bin/check-core-images")
        git(repo, "commit", "-m", "initial")
        git(repo, "remote", "add", "origin", origin)
        git(repo, "push", "-u", "origin", "main")
        git(repo, "commit", "--allow-empty", "-m", "not on main") if off_main
        sha = git(repo, "rev-parse", "HEAD").strip

        File.write(File.join(bin, "docker"), docker_script)
        File.chmod(0o755, File.join(bin, "docker"))

        output, status = Open3.capture2e(
          { "CORE_IMAGE" => "registry.example/acme/durable-assistants", "PATH" => "#{bin}:#{ENV.fetch('PATH')}" },
          "/bin/sh", File.join(ROOT, script), sha, chdir: repo
        )
        [ output, status, sha ]
      end
    end

    def git(chdir, *args)
      output, status = Open3.capture2e("git", *args, chdir:)
      raise "git #{args.join(' ')} failed:\n#{output}" unless status.success?
      output
    end
end
