require "test_helper"
require "application_system_test_case"

# The system tests keep their scratch files in /dev/shm when it has room
# (ApplicationSystemTestCase). It is often mounted noexec, so a test outside them
# that runs a script it wrote to a temporary folder (deploy_gate_test,
# check_core_images_test) fails when both are loaded in one process.
#
# It lives with the system tests, and runs only in their process: loading
# ApplicationSystemTestCase gives each worker its own log (parallelize_setup),
# which in a process without them moves TestLogTest's log off /dev/shm.
class SystemTmpdirTest < ActiveSupport::TestCase
  test "a test beside the system tests runs a script it writes to a temporary folder" do
    Dir.mktmpdir do |dir|
      script = File.join(dir, "say")
      File.write(script, "#!/bin/sh\necho ran\n", perm: 0o755)
      assert system(script, out: File::NULL, err: File::NULL), "#{script} did not run"
    end
  end
end
