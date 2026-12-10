require "test_helper"

class Agent::ReportingConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @owner = User.create!(oidc_sub: "reporting-concurrency", email: "trees@example.com", name: "Trees")
    @workspace = @owner.personal_workspace
  end

  teardown do
    @workspace&.agents&.destroy_all
    @workspace&.destroy!
    @owner&.destroy!
  end

  test "two concurrent moves cannot commit opposite reporting lines" do
    aster, pip = %w[ Aster Pip ].map { @owner.start_agent(it, workspace: @workspace) }

    results = move_at_once([ aster, pip ], [ pip, aster ])

    assert_equal [ false, true ], results.map(&:first).sort_by(&:to_s)
    assert_match(/cannot report to itself or its reports/, results.find { |success, _| !success }.last.sole)
    assert_equal 1, @workspace.agents.where.not(parent_id: nil).count
  end

  test "two concurrent moves with disjoint endpoints cannot make a fourth level" do
    aster, rill, pip, sable = %w[ Aster Rill Pip Sable ].map { @owner.start_agent(it, workspace: @workspace) }
    pip.update!(parent_id: rill.id)

    results = move_at_once([ rill, aster ], [ sable, pip ])

    assert_equal [ false, true ], results.map(&:first).sort_by(&:to_s)
    assert_match(/Reporting trees have at most three levels/, results.find { |success, _| !success }.last.sole)
    assert_equal 2, @workspace.agents.where.not(parent_id: nil).count
  end

  private
    def move_at_once(*moves)
      @workspace.agents.load
      ready, start = Queue.new, Queue.new

      results = moves.map do |child, manager|
        Thread.new do
          Agent.with_connection do
            agent = @workspace.agents.find(child.id)
            ready << true
            start.pop
            [ agent.update(parent_id: manager.id), agent.errors.full_messages ]
          end
        end
      end

      moves.size.times { ready.pop }
      moves.size.times { start << true }
      results.map(&:value)
    end
end
