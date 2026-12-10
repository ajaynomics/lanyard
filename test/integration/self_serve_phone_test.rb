require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A self-serve workspace has no voip.ms account of its own, so its agents'
# phone tools would reach the install's (DurableAssistants::Voipms.configured?):
# every number on it, where each forwards, and a number nobody holds yet. There
# its agents get no phone tools, and nobody sets a number by hand; only the
# install's pool gives one (docs/phone.md).
class SelfServePhoneTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include VoipmsTestHelper

  PHONE_TOOLS = %w[ phone_number_settings change_phone_number_settings ].freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.update!(tool_names: @agent.tool_names | PHONE_TOOLS)
    @workspace = @agent.workspace
    @voipms = stub_request(:any, /voip\.ms/).to_return(body: { status: "success", dids: [] }.to_json)
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a self-serve agent is never offered the phone tools, and a call to list the install's numbers reaches nothing" do
    assert_equal PHONE_TOOLS, PHONE_TOOLS.reject { @workspace.tool_off?(it) } # an ordinary workspace keeps them

    @workspace.update!(self_serve: true)
    assert_equal PHONE_TOOLS, PHONE_TOOLS.select { @agent.reload.tool_off?(it) }
    conversation = create_conversation(@agent)
    PHONE_TOOLS.each { assert_nil conversation.tool(it), "#{it} is not among the agent's tools" }

    call = invocation_payload(conversation, tool: "phone_number_settings", arguments: { "list" => true })
    post "/agent/invocations", params: call, headers: rails_bearer, as: :json
    assert_response :success
    assert response.parsed_body["isError"], response.parsed_body.inspect
    assert_not_requested @voipms
  end

  test "in a self-serve workspace nobody gives an agent a number by hand, in its Channels or through the model" do
    @agent.update!(phone_number: "6475550123")
    @workspace.update!(self_serve: true)

    get agent_channels_path(@agent)
    assert_response :success
    assert_select "#phone_number input[name='agent[phone_number]']", count: 0
    assert_select "#phone_number", /\(647\) 555-0123/
    assert_select "#phone_number", text: /given by the install/, count: 0

    patch agent_phone_number_path(@agent), params: { agent: { phone_number: "4165550199" } }
    assert_redirected_to agent_channels_path(@agent)
    assert_match(/given by the install/, flash[:alert])
    patch agent_phone_number_path(@agent), params: { agent: { phone_number: "" } }
    assert_equal "6475550123", @agent.reload.phone_number

    assert_not @agent.update(phone_number: "4165550199")
    assert_includes @agent.errors[:phone_number], "is given by the install in a self-serve workspace"
    helper = @workspace.agents.build(@agent.attributes.slice(*%w[ user_id instructions model thinking_level time_zone ]).merge(name: "Helper", phone_number: "4165550199"))
    assert_not helper.valid?
    assert_includes helper.errors[:phone_number], "is given by the install in a self-serve workspace"
    assert_not_requested @voipms
  end

  test "an ordinary workspace still gives its agent any number by hand" do
    patch agent_phone_number_path(@agent), params: { agent: { phone_number: "4165550199" } }
    assert_equal "4165550199", @agent.reload.phone_number
  end
end
