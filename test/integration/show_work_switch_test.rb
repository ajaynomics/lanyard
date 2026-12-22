require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Show assistant work, in Settings › You: the thread page says the person's choice ([data-show-work]), which
# the stylesheet reads to hide the work for them alone, since one broadcast draws the thread for every member.
class ShowWorkSwitchTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the signed-in person
    @conversation = create_conversation(@user.agents.sole)
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "someone new starts with it off; the thread page says so, and its Details are work" do
    assert_equal false, @user.show_work?
    get conversation_page_path(@conversation)
    assert_response :success
    assert_select ".chat-layout[data-show-work=false]"
    assert_select ".status-line__details.work > summary", "Details"
  end

  test "turned on in Settings › You, the page says so; turned off, it says that again" do
    get settings_account_path
    assert_select "form[action=?] input#show_work[type=checkbox][role=switch][name=?]:not([checked])", settings_account_path, "user[show_work]"
    assert_select "label[for=show_work]", text: /Show assistant work/
    # Word for word.
    assert_select "label[for=show_work] .ui-row__detail", text: "How each reply was worked out: the thinking and every step.", count: 1

    patch settings_account_path, params: { user: { show_work: "1" } }
    assert_redirected_to settings_account_path
    assert_equal true, @user.reload.show_work?
    get settings_account_path
    assert_select "input#show_work[checked]"
    get conversation_page_path(@conversation)
    assert_select ".chat-layout[data-show-work=true]"

    patch settings_account_path, params: { user: { show_work: "0" } }
    assert_equal false, @user.reload.show_work?
    get conversation_page_path(@conversation)
    assert_select ".chat-layout[data-show-work=false]"
  end

  test "a self-serve owner's switch names no tool or agent, and turning it on keeps her floor: no raw detail" do
    @user.agents.sole.workspace.update!(self_serve: true)
    get settings_account_path
    row = css_select("label[for=show_work]").text.squish
    assert_no_match(/\b(?:agents?|tools?|AI)\b/i, row)

    patch settings_account_path, params: { user: { show_work: "1" } }
    @conversation.invocations.create!(task_id: "7", call_id: "toolu_done", tool_name: "forget_note", arguments: { "key" => "dentist" },
      digest: "done", state: "succeeded", result: { "ok" => true })
    @conversation.messages.create!(entry_key: "ran", entry_id: 1, role: "assistant", content: "",
      tool_calls: [ { "id" => "toolu_done", "name" => "forget_note", "arguments" => { "key" => "dentist" } } ])
    get conversation_page_path(@conversation)
    assert_select ".chat-layout[data-show-work=true]"
    assert_select ".ui-trace.work .ui-trace__title", "Done"
    assert_select ".ui-trace .ui-code", count: 0
  end
end
