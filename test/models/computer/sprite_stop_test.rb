require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# A Sprite stops, its files kept, when its computer is turned off or switched
# away, or when its conversation is archived; work still running is untouched
# Stopped, never deleted: removal is for a deleted agent alone.
class Computer::SpriteStopTest < ActiveJob::TestCase
  include AgentTestHelper

  setup do
    @agent = create_user.agents.sole
    @agent.conversation.update_columns(durable_id: "12")
  end

  test "turning a Sprite off stops it, and never removes it" do
    computer = @agent.create_computer!(provider: "sprites", state: "on")

    assert_enqueued_with(job: ComputerStopJob, args: [ @agent, computer.name, %w[ 12 ] ]) do
      computer.update!(state: "off")
    end
    assert_no_enqueued_jobs(only: ComputerRemovalJob)
  end

  test "switching a computer away from its Sprite stops the Sprite it had" do
    computer = @agent.create_computer!(provider: "sprites", state: "on")
    name = computer.name

    assert_enqueued_with(job: ComputerStopJob, args: [ @agent, name, %w[ 12 ] ]) do
      computer.update!(provider: "local")
    end
    assert_no_enqueued_jobs(only: ComputerRemovalJob)
  end

  test "an SSH computer that keeps its Sprite for the screen keeps it running, until it is turned off" do
    ssh = { workspace_id: @agent.workspace_id.to_s, agent_ids: @agent.id.to_s, host: "work.example.test", user: "runner",
            base: "/srv/work", keyring: "configured-review" }
    with_setting(:pi_durable, :computers, %w[ sprites configured_ssh ]) do
      with_setting(:pi_durable, :configured_ssh, ssh) do
        computer = @agent.create_computer!(provider: "sprites", state: "on")
        assert_no_enqueued_jobs(only: ComputerStopJob) { computer.update!(provider: "configured_ssh") }
        assert computer.reload.retains_browser?

        assert_enqueued_with(job: ComputerStopJob, args: [ @agent, computer.name, %w[ 12 ] ]) do
          computer.update!(state: "off")
        end
      end
    end
  end

  test "a computer with no Sprite, one already off, or any other change stops nothing" do
    computer = @agent.create_computer!(provider: "local", state: "on")
    assert_no_enqueued_jobs(only: ComputerStopJob) { computer.update!(state: "off") }

    computer.update!(provider: "sprites")
    assert_no_enqueued_jobs(only: ComputerStopJob) { computer.update!(provider: "local") }

    computer.update!(provider: "sprites", state: "on")
    assert_no_enqueued_jobs(only: ComputerStopJob) { computer.update!(notes_file: !computer.notes_file) }
  end

  test "archiving a conversation stops its Sprite; one with no Sprite, or no sidecar conversation yet, stops nothing" do
    @agent.create_computer!(provider: "sprites", state: "on")
    conversation = @agent.conversation

    assert_enqueued_with(job: ComputerStopJob, args: [ @agent, @agent.computer.name, %w[ 12 ] ]) { conversation.archive }
    assert_no_enqueued_jobs(only: ComputerRemovalJob)

    conversation.unarchive
    @agent.computer.update!(state: "off")
    assert_no_enqueued_jobs(only: ComputerStopJob) { conversation.archive }

    conversation.unarchive
    @agent.computer.update!(state: "on")
    conversation.update_columns(durable_id: nil)
    assert_no_enqueued_jobs(only: ComputerStopJob) { conversation.reload.archive }
  end
end
