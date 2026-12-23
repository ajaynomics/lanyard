require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Computer::BoxdSwitchTest < ActiveJob::TestCase
  include AgentTestHelper

  test "dry run reports what would switch without changing records or enqueuing jobs" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      with_setting(:pi_durable, :self_serve_boxd, true) do
        agent = create_self_serve_sprite_agent(name: "DrySprite", durable_id: "12")
        already = create_self_serve_boxd_agent(name: "DryBoxd")

        result = nil
        assert_no_enqueued_jobs do
          result = Computer::BoxdSwitch.new([ agent.id, already.id ], dry_run: true).call
        end

        assert_equal({ dry_run: true, switched: [ agent.id ], already_boxd: [ already.id ] }, result)
        assert_equal "sprites", agent.computer.reload.provider
        assert_equal "boxd", already.computer.reload.provider
      end
    end
  end

  test "switches named sprites agents to boxd, stops old Sprites without deleting anything, validates without sprites, and is idempotent" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
      with_setting(:pi_durable, :self_serve_boxd, true) do
        first = create_self_serve_sprite_agent(name: "First", durable_id: "12")
        second = create_self_serve_sprite_agent(name: "Second", durable_id: "13")
        third = create_user(name: "Third").agents.sole
        third.computer&.destroy!
        third.create_computer!(provider: "sprites", state: "on", sprite_service: "eu")
        names = [ first, second, third ].map { it.computer.name }

        result = Computer::BoxdSwitch.new([ first.id, second.id, third.id ]).call

        assert_equal({ dry_run: false, switched: [ first.id, second.id, third.id ], already_boxd: [] }, result)
        [ first, second, third ].zip(names).each do |agent, original_name|
          computer = agent.computer.reload
          assert_equal "boxd", computer.provider
          assert_equal "on", computer.state
          assert_equal original_name, computer.name
          assert_nil computer.sprite_service
        end

        stop_jobs = enqueued_jobs.select { it["job_class"] == "ComputerStopJob" }
        removal_jobs = enqueued_jobs.select { it["job_class"] == "ComputerRemovalJob" }
        assert_equal 2, stop_jobs.size, "stops the two Sprites with conversations, files kept"
        assert_empty removal_jobs, "never deletes anything at Sprites or boxd"

        # Once sprites is removed from PI_DURABLE__COMPUTERS, switched computers still save cleanly.
        with_setting(:pi_durable, :computers, %w[ boxd ]) do
          [ first, second, third ].each { assert it.computer.reload.update!(notes_file: false) }
        end

        # Running again is idempotent: no changes, no jobs.
        again = nil
        assert_no_enqueued_jobs do
          again = Computer::BoxdSwitch.new([ first.id, second.id, third.id ]).call
        end
        assert_equal({ dry_run: false, switched: [], already_boxd: [ first.id, second.id, third.id ] }, again)
      end
    end
  end

  test "refuses atomically without touching any agent on empty, missing, non-sprites, or disallowed boxd config" do
    with_setting(:pi_durable, :computers, %w[ sprites boxd ssh ]) do
      with_setting(:pi_durable, :self_serve_boxd, true) do
        good = create_self_serve_sprite_agent(name: "GoodOne")
        no_computer = create_user(name: "Bare").agents.sole
        no_computer.computer&.destroy!
        ssh_agent = create_user(name: "Ssh").agents.sole
        ssh_agent.computer&.destroy!
        ssh_agent.create_computer!(provider: "ssh", state: "off")

        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([]).call }
        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ "abc" ]).call }
        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ 0 ]).call }
        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ good.id, 999_999 ]).call }
        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ good.id, no_computer.id ]).call }
        assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ good.id, ssh_agent.id ]).call }
        assert_equal "sprites", good.computer.reload.provider, "atomic refusal leaves valid siblings untouched"
        assert_equal({ dry_run: true, switched: [ good.id ], already_boxd: [] }, Computer::BoxdSwitch.new([ good.id.to_s ], dry_run: true).call)
      end

      good = create_self_serve_sprite_agent(name: "GoodTwo")
      error = assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ good.id ]).call }
      assert_match "PI_DURABLE__SELF_SERVE_BOXD", error.message
      assert_equal "sprites", good.computer.reload.provider
    end

    with_setting(:pi_durable, :computers, %w[ sprites ]) do
      good = create_self_serve_sprite_agent(name: "GoodThree")
      error = assert_raises(Computer::BoxdSwitch::Refused) { Computer::BoxdSwitch.new([ good.id ]).call }
      assert_match "PI_DURABLE__COMPUTERS", error.message
    end
  end

  private
    def create_self_serve_sprite_agent(name:, durable_id: nil)
      agent = create_user(name: name).agents.sole
      agent.workspace.update!(self_serve: true)
      agent.computer&.destroy!
      agent.create_computer!(provider: "sprites", state: "on")
      agent.conversation.update_columns(durable_id: durable_id) if durable_id
      agent.reload
    end

    def create_self_serve_boxd_agent(name:)
      agent = create_user(name: name).agents.sole
      agent.workspace.update!(self_serve: true)
      agent.computer&.destroy!
      agent.create_computer!(provider: "boxd", state: "on")
      agent.reload
    end
end
