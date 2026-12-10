require "test_helper"

# No response says how long the server took: Rack::Runtime's X-Runtime is not in the stack.
class ResponseRuntimeTest < ActionDispatch::IntegrationTest
  test "a page carries no X-Runtime" do
    get sign_in_path

    assert_response :success
    assert_nil response.headers["X-Runtime"]
  end
end
