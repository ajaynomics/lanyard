require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Every page of an assistant's is under her address, /maya/agents/ada and
# /maya/agents/ada/<section>: an old link by her id lands there, and the
# Settings sidebar and her page link there.
class AgentSectionAddressesTest < ApplicationSystemTestCase
  include AgentTestHelper

  SECTIONS = %w[ instructions tools skills prompts routines permissions credentials helpers computer channels tasks ].freeze
  SIDEBAR = %w[ instructions tools skills prompts routines permissions credentials ].freeze

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "each old address lands at her address, and the sidebar links her pages there" do
    sign_in_via_ajent
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person this test signed in
    agent.user.update!(username: "maya")
    address = "/maya/agents/#{agent.handle}"

    [ 1280, 390 ].each do |width|
      page.current_window.resize_to(width, 900)

      visit "/agents/#{agent.id}"
      assert_current_path address
      SECTIONS.each do |section|
        visit "/agents/#{agent.id}/#{section}"
        assert_current_path "#{address}/#{section}"
      end

      visit "#{address}/tools"
      SIDEBAR.each { |section| assert_link href: "#{address}/#{section}", visible: :all }
      assert_link href: address, visible: :all
      assert_no_link href: %r{\A/agents/#{agent.id}(/|\z)}, visible: :all
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
