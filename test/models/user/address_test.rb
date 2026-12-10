require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The street address a person gives signing up (SignUp) is private: it is
# stored sealed, never as the words they typed, and reads back as them.
class User::AddressTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "a street address is stored sealed and reads back as given" do
    user = create_user
    user.update!(address: "100 Queen St W, Toronto, ON M5H 2N2")

    stored = User.connection.select_value(User.where(id: user.id).select(:address).to_sql)
    assert_not_includes stored.to_s, "Queen St", "the address column holds no plaintext"
    assert ActiveRecord::Encryption::Encryptor.new.encrypted?(stored), "the address column holds a sealed value"
    assert_equal "100 Queen St W, Toronto, ON M5H 2N2", user.reload.address
  end
end
