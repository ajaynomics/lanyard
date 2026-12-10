require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Message bodies are stored sealed. A person still reads their thread, sees
# its newest words in the list and finds it by search, for a message written
# sealed and for one written as plaintext before sealing began.
class SealedContentTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @user.made_agents.destroy_all
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "idle" }.to_json)
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a sealed message and one from before sealing both show in the thread, the list and search" do
    lunch = @user.start_agent("Lunch").conversation.tap { it.update_columns(durable_id: "d-1") }
    older = lunch.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Where shall we eat?")
    Message.where(id: older.id).update_all([ "content = ?", "Where shall we eat?" ]) # as written before sealing
    sealed = lunch.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "Try the pastéis in Belém")
    assert ActiveRecord::Encryption.encryptor.encrypted?(sealed.reload.content_before_type_cast), "the reply is stored sealed"
    assert_not ActiveRecord::Encryption.encryptor.encrypted?(older.reload.content_before_type_cast), "the question is stored as before"
    @user.start_agent("Groceries").conversation.update_columns(durable_id: "d-2")

    visit conversation_path(lunch)
    assert_text "Where shall we eat?"
    assert_text "Try the pastéis in Belém"

    choose_the_list
    assert_selector "#row_conversation_#{lunch.id}", text: "Try the pastéis in Belém"
    find("summary[aria-label='Sort and filter']").click
    select "Lunch", from: "Search in"
    fill_in "Search agents", with: "pastéis\n"
    assert_selector ".conversation-row", count: 1
    assert_selector ".conversation-row__link", text: "Lunch"
  end
end
