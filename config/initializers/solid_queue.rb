# The connections that bring mail and texts in seconds (MailIdler, #262) live
# with the job role's mail worker (config/queue.yml), and start and stop with
# it alone: the role's workers are threads of one process
# (config/job_role.rb), so another worker stopping must not take the idler
# with it. A worker that dies is replaced by Solid Queue's supervisor, and the
# idler starts with it; EmailFetchJob's minute covers the gap.
SolidQueue.on_worker_start do |worker|
  MailIdler.start if worker.queues.include?(MailIdler::QUEUE)
end

SolidQueue.on_worker_stop do |worker|
  MailIdler.stop if worker.queues.include?(MailIdler::QUEUE)
end

# That one process restarts itself between calls past its memory limit
# (MemoryWatchdog). A forked supervisor runs no jobs, so it has none to watch.
SolidQueue.on_start do |supervisor|
  MemoryWatchdog.start if supervisor.is_a?(SolidQueue::AsyncSupervisor)
end

SolidQueue.on_stop { MemoryWatchdog.stop }
