require "test_helper"
require "open3"

# Runs the JavaScript error-handling contracts directly against the app's real
# Stimulus controllers and scripts under Node's native test runner.
class LoudJsContractTest < ActiveSupport::TestCase
  test "client scripts handle import, timeout, and promise rejections loudly" do
    script = Rails.root.join("test/test_helpers/loud_js_contract.mjs")
    output, status = Open3.capture2e("node", "--test", script.to_s, chdir: Rails.root)
    assert status.success?, output
  end
end
