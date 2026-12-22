# Reading Concourse: its event log, held open or rung by a push, and the
# inbox sweep under both, every minute or, while rung, every five. What it
# reads is delivered by the model (ConcourseAgent#receive, #follow).
module ConcourseAgent::Listening
  extend ActiveSupport::Concern

  OUTBOUND_PER_SWEEP = 20
  # A sent task older than this is followed only when an event names it; the
  # sweep, a net for lost events, keeps to recent work, even catching up after
  # a gap the event log no longer covers.
  SWEEP_SENT_FOR = 7.days
  LISTEN_FOR = 15.minutes
  # Rung by Concourse's pushes, the sweep is only the net for a lost ring, so
  # mail a lost ring missed arrives within five minutes, not one (#238).
  PUSHED_SWEEP_EVERY = 5.minutes

  # Whether the minute's sweep (ConcourseSweepJob) reads this agent now:
  # every minute, or every PUSHED_SWEEP_EVERY while Concourse rings for it.
  # A sweep ends by writing checked_at, seconds after the minute it began;
  # the half minute's slack keeps it from slipping to the sixth. A check from
  # the Channels page writes it too, which only delays the next sweep.
  def sweep_due?
    !(admitted? && pushed?) || checked_at.nil? || checked_at <= (PUSHED_SWEEP_EVERY - 30.seconds).ago
  end

  # Reads Concourse's event log for LISTEN_FOR: each task an event names is
  # read and delivered (or, if this agent sent it, followed) at once, and the
  # server's cursor moves only after, so a listener that dies hands the same
  # events to the next. The log can miss events and keeps 30 days; the
  # minute's sweep catches anything it misses, and after a gap Concourse no
  # longer covers, the cursor jumps to what it keeps and a sweep runs now.
  # Mail goes in at the agent's next step, mid-turn if it is working
  # (ConcourseAgent#receive). Rung by a push, it reads what is there without
  # waiting, until nothing is new, and stops. One not admitted, or a bridge
  # not yet approved, reads nothing.
  def listen(client = self.client, deadline: LISTEN_FOR.from_now)
    return unless speaks?
    while Time.current < deadline
      page = pushed? ? client.events(wait: 0) : client.events
      break if page["events"].empty? && pushed?
      page["events"].group_by { it["task_id"] }.each do |task_id, events|
        take(client, task_id)
      end
      client.acknowledge(page["cursor"]) if page["events"].any?
    end
  rescue DurableAssistants::Concourse::Client::Error => problem
    raise unless problem.status == 410
    client.acknowledge(client.events(after: 0, wait: 0, limit: 1)["oldest"] - 1)
    ConcourseSweepJob.perform_later(self)
  end

  # Reads the newest page of the inbox and one further back from the
  # cursor, as the Pi connector does, then checks on tasks this agent sent
  # in the last SWEEP_SENT_FOR, OUTBOUND_PER_SWEEP at a time (#sent_to_follow).
  # An agent not yet admitted reads nothing: the sweep only asks again
  # whether it is. A bridge waiting for its workspace's owner reads nothing
  # either. Refused outright, it asks where it stands now, in case an owner
  # took it out or Concourse retired it.
  def sweep
    return recheck unless admitted?
    return if waiting_for_owner?
    PollingOutage.new("concourse_sweep/#{id}", context: { concourse_agent_id: id, agent_id: agent_id }).ride_out([ DurableAssistants::Concourse::Client::Error ]) do
      client = self.client
      head = client.inbox
      page = cursor.present? ? client.inbox(cursor) : head
      (page.equal?(head) ? head["tasks"] : head["tasks"] + page["tasks"]).each { receive(it) }
      update!(cursor: page["nextPageToken"].presence)
      sent_to_follow.each { follow(client, it) }
      update!(checked_at: Time.current, check_error: nil)
    rescue DurableAssistants::Concourse::Client::Error => problem
      update!(checked_at: Time.current, check_error: problem.message.truncate(500))
      check if problem.status.in?([ 401, 403 ])
      raise
    end
  end

  private
    # The next of its recent open sent tasks, by id, after the last one the
    # sweep before followed, and from the first again past the end. Where it
    # got to is kept in the cache, not on the tasks, whose updated_at says
    # when a reply last came (PeerTask#unread_replies?); a cache that lost it
    # starts at the first.
    def sent_to_follow
      recent = tasks.outbound.open.where(created_at: SWEEP_SENT_FOR.ago..).order(:id).limit(OUTBOUND_PER_SWEEP)
      key = "concourse_agents/#{id}/followed_through"
      batch = recent.where(id: Rails.cache.read(key).to_i.next..).to_a.presence || recent.to_a
      Rails.cache.write(key, batch.last&.id, expires_in: SWEEP_SENT_FOR)
      batch
    end

    def take(client, task_id)
      if (peer_task = tasks.outbound.find_by(task_id: task_id))
        follow(client, peer_task)
      else
        receive(client.task(task_id))
      end
    rescue DurableAssistants::Concourse::Client::Error => problem
      raise unless problem.status == 404 # gone, or no longer this agent's to see
    end
end
