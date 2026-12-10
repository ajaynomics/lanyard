require "test_helper"
require_relative "../../config/job_role"

# A tool call waited minutes behind sweeps and broadcasts on the job role's
# three shared threads, past Invocation::RUN_LIMIT (#238). What an agent or
# a person waits on goes on a queue with a worker of its own.
class CallsQueueTest < ActiveSupport::TestCase
  WAITED_ON = [ InvocationCallJob, InvocationWakeJob, InvocationPreviewJob ]

  test "what an agent or a person waits on goes on the calls queue, and the sweeps do not" do
    WAITED_ON.each { assert_equal "calls", it.new.queue_name, it.name }
    [ ConcourseSweepJob, ConversationRecoveryJob, ConcourseListenJob, Turbo::Streams::BroadcastStreamJob ].each do
      assert_equal "default", it.new.queue_name, it.name
    end
  end

  test "a phone call, listened to until it ends, holds a thread of the voice queue's own" do
    assert_equal "voice", VoiceAnswerJob.new.queue_name
  end

  test "production has a worker for the calls queue alone, beside the one for every queue, all within the job role's database pool" do
    workers = production_queue["workers"]
    assert_equal [ "calls", "mail", "voice", "*" ], workers.map { it["queues"] }
    # The workers are threads of one process, whose pool bin/jobs sizes
    # (config/job_role.rb): every worker's threads, plus 2 each for polling
    # and the heartbeat.
    assert_operator DurableAssistants::JobRole.connections("production"), :>=, workers.sum { it["threads"] + 2 }
  end

  private
    def production_queue
      YAML.load(ERB.new(Rails.root.join("config/queue.yml").read).result, aliases: true).fetch("production")
    end
end
