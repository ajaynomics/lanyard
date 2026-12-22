# Operator tasks on people.
#   bin/rails users:purge EMAIL=someone@example.test [DRY_RUN=1] [EXCEPT_USER_IDS=3,4] [EXCEPT_AGENT_IDS=7]
#   bin/rails users:purge USER_IDS=12,13 [DRY_RUN=1]
namespace :users do
  # Removes a test sign-up and all only it owns (User::Purge), so the same
  # sign-in can sign up again from scratch. EMAIL names one person (refused if
  # it names more or none); several go only by USER_IDS. A person or agent in
  # EXCEPT_USER_IDS or EXCEPT_AGENT_IDS is refused, even when named. Any
  # refusal stops the run with nothing removed. DRY_RUN=1 writes nothing and
  # prints what would go; the real run prints the same, then reads back.
  # Prints ids and counts only.
  desc "Remove a test sign-up and all only it owns, so it can sign up again; DRY_RUN=1 writes nothing"
  task purge: :environment do
    ids = ->(name) { ENV[name].to_s.split(",").map(&:strip).reject(&:empty?).map { Integer(it) } }
    abort "Name one person by EMAIL= or people by USER_IDS=, not both" if ENV["EMAIL"].present? == ENV["USER_IDS"].present?
    users = if ENV["EMAIL"].present?
      User.where("lower(email) = ?", ENV["EMAIL"].strip.downcase).to_a # tenancy-ok: the operator names the person to purge
    else
      User.where(id: ids.("USER_IDS")).to_a # tenancy-ok: the operator names the people to purge
    end
    abort "No such person" if users.empty?
    abort "That email names #{users.size} people (#{users.map(&:id).join(", ")}); name them by USER_IDS=" if ENV["EMAIL"].present? && users.many?

    purges = users.map { User::Purge.new(it) }
    refused = purges.filter_map do |purge|
      reason = purge.refusal(except_users: ids.("EXCEPT_USER_IDS"), except_agents: ids.("EXCEPT_AGENT_IDS"))
      reason ||= begin
        purge.counts
        nil
      rescue User::Purge::Refused => error
        error.message
      end
      "Refused #{purge.user.id}: #{reason}" if reason
    end
    abort refused.join("\n") if refused.any?

    dry = ENV["DRY_RUN"] == "1"
    puts "#{dry ? "Would purge" : "Purging"} #{users.size} #{"user".pluralize(users.size)}: #{users.map(&:id).join(", ")}"
    purges.each do |purge|
      puts "User #{purge.user.id}:"
      purge.counts.each { |table, rows| puts "  #{table}: #{rows}" }
      puts "Left upstream: #{purge.upstream.map { |what, n| "#{n} #{what}" }.join(", ")}"
      invited = purge.invitations
      puts "Approved invitations to their email: #{invited.size} (#{invited.join(", ")}); signing up again won't be a fresh self-serve sign-up" if invited.any?
    end
    next if dry

    emails = users.map { it.email.to_s.downcase }
    workspace_ids, agent_ids = purges.flat_map { it.workspaces.map(&:id) }, purges.flat_map { it.agents.map(&:id) }
    purges.each(&:purge!)
    puts "Purged #{users.size} #{"user".pluralize(users.size)}: #{users.map(&:id).join(", ")}"
    left = [ User.where(id: users.map(&:id)).count, Workspace.where(id: workspace_ids).count, Agent.where(id: agent_ids).count, # tenancy-ok: reading back what was purged
             User.where("lower(email) IN (?)", emails).count ] # tenancy-ok: reading back what was purged
    puts "Read back: #{left[0]} users, #{left[1]} workspaces, #{left[2]} agents, #{left[3]} users with that email"
    abort "Not all gone" if left.any?(&:positive?)
  end
end
