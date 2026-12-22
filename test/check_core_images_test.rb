require "digest"
require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rubygems/package"
require "stringio"
require "tmpdir"
require "zlib"

# bin/check-core-images, which the operator runs on each image before
# pushing it (docs/deployments.md).
class CheckCoreImagesTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  APP = "registry.example.com/example/core:revision"
  COMPUTER = "registry.example.com/example/core-agent:revision"

  def test_a_marker_in_a_deleted_layer_of_either_image_fails_the_check
    [ APP, COMPUTER ].each do |image|
      marker = "opt/bridge-components-pro/LICENSE"
      calls, output, status = check(image => {
        layers: [ tar(marker => "Synthetic licence"), tar("opt/.wh..wh..opq" => "") ]
      })

      assert_includes calls, "save #{image}"
      refute status.success?
      assert_includes output, "Pro component or licence marker"
      refute_includes output, marker
    end
  end

  def test_clean_images_pass
    files = { "rails/.env.example" => "", "rails/config/deploy.example.yml" => "",
      "rails/config/agents/assistant/agent.yml" => "", "opt/.wh..wh..opq" => "" }
    calls, output, status = check(APP => { layers: [ tar(files) ] })

    assert status.success?, output
    assert_equal [ "save #{APP}", "save #{COMPUTER}" ], calls
  end

  def test_an_unreadable_layer_fails_the_check
    incomplete = tar("opt/sample" => "synthetic").byteslice(0, 1024)
    _calls, output, status = check(COMPUTER => { layers: [ incomplete ] })

    refute status.success?
    assert_includes output, "could not read Docker image archive"
  end

  def test_generic_file_markers_are_refused_without_echoing_paths
    { "opt/example/LICENSE" => [ "Bridge Components Pro", "Pro component or licence marker" ],
      "opt/example/COPYING" => [ "Pro licence", "Pro component or licence marker" ],
      "rails/config/master.key" => [ "made-up", "credential or secret indicator" ],
      "rails/config/agents/templates.yml" => [ "made-up", "install configuration path" ],
      "rails/config/deploy.production.yml" => [ "made-up", "install configuration path" ] }.each do |path, (contents, message)|
      _calls, output, status = check(COMPUTER => { layers: [ tar(path => contents) ] })

      refute status.success?
      assert_includes output, message
      refute_includes output, path
    end
  end

  def test_a_credential_assignment_in_image_history_is_not_printed
    canary = "made-up-value-for-this-test"
    _calls, output, status = check(COMPUTER => {
      history: [ { "created_by" => "ENV EXAMPLE_TOKEN=#{canary}" } ]
    })

    refute status.success?
    assert_includes output, "credential or secret indicator"
    refute_includes output, canary
  end

  def test_failing_docker_save_surfaces_exit_status_without_stderr_paths
    Dir.mktmpdir("core-images-docker-fail") do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      secret_path = "/secret/path/foo"
      File.write(File.join(bin, "docker"), "#!/bin/sh\necho '#{secret_path}' >&2\nexit 42\n", perm: 0o755)
      out, err, status = Open3.capture3({ "PATH" => "#{bin}:/usr/bin:/bin" },
        "python3", File.join(ROOT, "bin/check-core-images"), APP, chdir: dir, unsetenv_others: true)
      combined = out + err

      refute status.success?
      assert_includes combined, "docker exited 42"
      refute_includes combined, secret_path
    end
  end

  def test_failing_source_paths_surfaces_git_exit_status_without_stderr_paths
    Dir.mktmpdir("core-images-git-fail") do |dir|
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      secret_repo = "/secret/repo/path"
      File.write(File.join(bin, "git"), "#!/bin/sh\necho '#{secret_repo}' >&2\nexit 128\n", perm: 0o755)
      out, err, status = Open3.capture3({ "PATH" => "#{bin}:/usr/bin:/bin" },
        "python3", File.join(ROOT, "bin/check-core-images"), "--source-paths", chdir: dir, unsetenv_others: true)
      combined = out + err

      refute status.success?
      assert_includes combined, "git exited 128"
      refute_includes combined, secret_repo
    end
  end

  def test_unexpected_bug_in_check_image_propagates_instead_of_being_masked
    script = <<~PY
      import importlib.machinery, importlib.util, sys
      path = sys.argv[1]
      loader = importlib.machinery.SourceFileLoader("check_core_images", path)
      spec = importlib.util.spec_from_loader("check_core_images", loader)
      mod = importlib.util.module_from_spec(spec)
      loader.exec_module(mod)
      def boom(_image):
          raise RuntimeError("bug")
      mod.check_image = boom
      mod.main(["registry.example.com/example/core:revision"])
    PY
    out, err, status = Open3.capture3("python3", "-c", script, File.join(ROOT, "bin/check-core-images"), unsetenv_others: true)
    combined = out + err

    refute status.success?
    assert_includes combined, "RuntimeError: bug"
    refute_includes combined, "could not read Docker image archive"
  end

  private
    # Runs the real script against a stand-in docker that only answers save.
    def check(images = {})
      Dir.mktmpdir("core-images") do |dir|
        bin = File.join(dir, "bin")
        FileUtils.mkdir_p(bin)
        File.write(File.join(bin, "docker"), <<~SH, perm: 0o755)
          #!/bin/sh
          set -eu
          [ "$1" = save ] || exit 64
          printf 'save %s\n' "$2" >> calls
          case "$2" in
            '#{APP}') cat app.tar ;;
            '#{COMPUTER}') cat computer.tar ;;
            *) exit 64 ;;
          esac
        SH
        File.binwrite(File.join(dir, "app.tar"), docker_save(APP, **images.fetch(APP, {})))
        File.binwrite(File.join(dir, "computer.tar"), docker_save(COMPUTER, **images.fetch(COMPUTER, {})))
        out, err, status = Open3.capture3({ "PATH" => "#{bin}:/usr/bin:/bin" },
          "python3", File.join(ROOT, "bin/check-core-images"), APP, COMPUTER, chdir: dir, unsetenv_others: true)
        calls = File.exist?(File.join(dir, "calls")) ? File.readlines(File.join(dir, "calls"), chomp: true) : []
        [ calls, out + err, status ]
      end
    end

    def docker_save(tag, layers: [ tar("opt/sample" => "synthetic") ], history: [])
      files = layers.to_h do |layer|
        if tag == APP
          [ "#{Digest::SHA256.hexdigest(layer)}/layer.tar", layer ]
        else
          blob = Zlib.gzip(layer)
          [ "blobs/sha256/#{Digest::SHA256.hexdigest(blob)}", blob ]
        end
      end
      manifest = [ { "RepoTags" => [ tag ], "Config" => "config.json", "Layers" => files.keys } ]
      config = {
        "config" => { "Env" => [ "PATH=/usr/bin:/bin" ] }, "history" => history,
        "rootfs" => { "diff_ids" => layers.map { |layer| "sha256:#{Digest::SHA256.hexdigest(layer)}" } }
      }
      tar(files.merge("manifest.json" => JSON.generate(manifest), "config.json" => JSON.generate(config)))
    end

    def tar(files)
      StringIO.new("".b).tap do |io|
        Gem::Package::TarWriter.new(io) do |archive|
          files.each do |name, bytes|
            archive.add_file_simple(name, 0o644, bytes.bytesize) { |entry| entry.write(bytes) }
          end
        end
      end.string
    end
end
