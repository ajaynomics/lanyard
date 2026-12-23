# Records the image of every conversation's Sprite from the Sprites platform's
# own record, through the sidecar's lookup, which wakes nothing
# (docs/computers.md, "An older image"). Safe to run again.
#
#   bin/rails computers:images
namespace :computers do
  desc "Record each Sprite's image from the Sprites platform (docs/computers.md)"
  task images: :environment do
    computers = Computer.where.not(provider: "local") # tenancy-ok: an operator's one-off over every computer; each asks only for its own agent's conversations
    tally = computers.find_each.map(&:look_up_images).reduce({}) { |sum, counts| sum.merge(counts) { |_, a, b| a + b } }
    unanswered = tally.fetch(:unanswered, 0)
    puts "Sprite images recorded: #{tally.fetch(:recorded, 0)}. No image on record: #{tally.fetch(:unknown, 0)}. " \
      "The sidecar could not answer: #{unanswered}."
    abort "#{unanswered} #{"Sprite".pluralize(unanswered)} went unanswered" if unanswered.positive?
  end

  # Switches named agents' computers from Sprites to boxd (Computer::BoxdSwitch).
  # Safe to run again; never deletes anything on Sprites or boxd.
  #
  #   AGENT_IDS=8,10,37 DRY_RUN=1 bin/rails computers:switch_to_boxd
  #   AGENT_IDS=8,10,37 bin/rails computers:switch_to_boxd
  desc "Switch named agents' computers from Sprites to boxd; DRY_RUN=1 writes nothing"
  task switch_to_boxd: :environment do
    raw = ENV["AGENT_IDS"].to_s.split(",").map(&:strip).reject(&:empty?)
    abort "Pass comma-separated AGENT_IDS=8,10,37" if raw.empty?
    result = Computer::BoxdSwitch.new(raw, dry_run: ENV["DRY_RUN"] == "1").call
    verb = result[:dry_run] ? "Would switch" : "Switched"
    puts "#{verb} to boxd (#{result[:switched].size}): #{result[:switched].join(", ").presence || "none"}"
    puts "Already boxd (#{result[:already_boxd].size}): #{result[:already_boxd].join(", ").presence || "none"}"
  rescue Computer::BoxdSwitch::Refused => error
    abort error.message
  end
end
