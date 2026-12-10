require "erb"
require "yaml"

module DurableAssistants
  # The job role (bin/jobs) as one process. Forked, Solid Queue ran a process
  # for each worker in config/queue.yml, each a whole copy of the app, and
  # the role's memory was their sum. In Solid Queue's async mode the workers,
  # the dispatcher and the scheduler are threads of one process; each worker
  # keeps its own threads, so what an agent waits on, mail and phone calls
  # still have threads of their own (#238, #262).
  #
  # One process has one database pool, so it needs a connection for every
  # worker's threads at once. bin/jobs reads this before the app boots,
  # which is when config/database.yml sizes the pool from RAILS_MAX_THREADS.
  module JobRole
    QUEUE = File.expand_path("queue.yml", __dir__)
    # Each worker's poller and heartbeat.
    PER_WORKER = 2
    # The supervisor's heartbeat and maintenance, the dispatcher's poller,
    # maintenance and heartbeat, the scheduler's heartbeat and the task it
    # enqueues, and a mail idler's watcher enqueuing a read.
    BESIDE_WORKERS = 8

    def self.prepare(env, environment:)
      env["SOLID_QUEUE_SUPERVISOR_MODE"] ||= "async"
      return unless env["SOLID_QUEUE_SUPERVISOR_MODE"] == "async"

      env["RAILS_MAX_THREADS"] = [ env["RAILS_MAX_THREADS"].to_i, connections(environment) ].max.to_s
    end

    def self.connections(environment)
      workers(environment).sum { it.fetch("threads") + PER_WORKER } + BESIDE_WORKERS
    end

    def self.workers(environment)
      YAML.load(ERB.new(File.read(QUEUE)).result, aliases: true).fetch(environment).fetch("workers")
    end
  end
end
