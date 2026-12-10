require "test_helper"
require_relative "../config/job_role"

# The job role was a forked process for each worker in config/queue.yml, each
# a whole copy of the app, and its memory their sum: seven processes, 1.5 GiB,
# and the kernel's kill at the container's cap. bin/jobs now runs one process
# whose workers are threads (config/job_role.rb), each worker keeping threads
# of its own (#238, #262), and the process restarts itself between calls once
# it grows past its limit (MemoryWatchdog).
class JobRoleTest < ActiveSupport::TestCase
  Worker = Struct.new(:queues)

  test "bin/jobs runs every worker as a thread of one process, with a connection for each thread" do
    env = {}
    DurableAssistants::JobRole.prepare(env, environment: "production")

    assert_equal "async", env["SOLID_QUEUE_SUPERVISOR_MODE"]
    assert_equal DurableAssistants::JobRole.connections("production").to_s, env["RAILS_MAX_THREADS"]
  end

  test "one process needs a connection for every worker's threads, its poller and its heartbeat, and one more for the mail idler" do
    workers = production_queue["workers"]

    assert_operator DurableAssistants::JobRole.connections("production"), :>, workers.sum { it["threads"] + 2 }
  end

  test "a bigger pool an operator set is kept, and a smaller one is raised to what the threads need" do
    needed = DurableAssistants::JobRole.connections("production")

    bigger = { "RAILS_MAX_THREADS" => (needed + 10).to_s }
    DurableAssistants::JobRole.prepare(bigger, environment: "production")
    assert_equal (needed + 10).to_s, bigger["RAILS_MAX_THREADS"]

    smaller = { "RAILS_MAX_THREADS" => "5" }
    DurableAssistants::JobRole.prepare(smaller, environment: "production")
    assert_equal needed.to_s, smaller["RAILS_MAX_THREADS"], "five connections would leave the workers' threads waiting on each other"
  end

  test "forked, as an operator may still choose, each process keeps its own pool" do
    env = { "SOLID_QUEUE_SUPERVISOR_MODE" => "fork", "RAILS_MAX_THREADS" => "5" }
    DurableAssistants::JobRole.prepare(env, environment: "production")

    assert_equal "fork", env["SOLID_QUEUE_SUPERVISOR_MODE"]
    assert_equal "5", env["RAILS_MAX_THREADS"]
  end

  test "bin/jobs prepares the role before the app boots, so the pool is sized when the databases connect" do
    script = Rails.root.join("bin/jobs").read

    assert_operator script.index("JobRole.prepare(ENV"), :<, script.index("config/environment")
  end

  # The workers share one process now: a worker stopping must not stop the
  # idler that lives with the mail worker.
  test "only the mail worker starts and stops the mail idler" do
    started, stopped = 0, 0
    with_singleton(MailIdler, start: -> { started += 1 }, stop: -> { stopped += 1 }) do
      [ "calls", "voice", "*" ].each do |queue|
        run_hooks SolidQueue::Worker, :start, Worker.new([ queue ])
        run_hooks SolidQueue::Worker, :stop, Worker.new([ queue ])
      end
      assert_equal [ 0, 0 ], [ started, stopped ], "another worker took the idler with it"

      run_hooks SolidQueue::Worker, :start, Worker.new([ MailIdler::QUEUE ])
      run_hooks SolidQueue::Worker, :stop, Worker.new([ MailIdler::QUEUE ])
      assert_equal [ 1, 1 ], [ started, stopped ]
    end
  end

  test "the one process watches its own memory; a forked supervisor runs no jobs and does not" do
    watched = 0
    with_singleton(MemoryWatchdog, start: -> { watched += 1 }, stop: -> { }) do
      run_hooks SolidQueue::Supervisor, :start, SolidQueue::Supervisor.allocate
      assert_equal 0, watched, "forked"

      run_hooks SolidQueue::Supervisor, :start, SolidQueue::AsyncSupervisor.allocate
      assert_equal 1, watched
    end
  end

  private
    def production_queue
      YAML.load(ERB.new(Rails.root.join("config/queue.yml").read).result, aliases: true).fetch("production")
    end

    # Solid Queue calls each hook with the process it ran in.
    def run_hooks(kind, event, process)
      kind.lifecycle_hooks.fetch(event).each { it.call(process) }
    end

    def with_singleton(object, **replacements)
      originals = replacements.keys.to_h { [ it, object.method(it) ] }
      replacements.each { |name, body| object.define_singleton_method(name) { |*| body.call } }
      yield
    ensure
      originals.each { |name, original| object.define_singleton_method(name, original) }
    end
end
