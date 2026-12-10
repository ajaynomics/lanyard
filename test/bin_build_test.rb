require "minitest/autorun"
require "open3"

# bin/build, which the operator runs to push both Core images for a commit on
# main (docs/deployments.md). The registry is the operator's to name, in
# CORE_IMAGE: no install's host is written in the script.
class BinBuildTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def test_without_core_image_it_stops_before_fetching_or_building_anything
    output, status = Open3.capture2e({ "CORE_IMAGE" => nil, "PATH" => "/nonexistent" }, "/bin/sh", File.join(ROOT, "bin/build"), "0" * 40)

    refute status.success?
    assert_match "set CORE_IMAGE to <registry>/<owner>/durable-assistants", output
  end

  def test_names_no_registry_host_of_its_own
    refute_match(/\d+\.\d+\.\d+\.\d+:\d+|localhost:\d+/, File.read(File.join(ROOT, "bin/build")))
  end
end
