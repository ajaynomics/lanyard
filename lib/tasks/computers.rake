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
end
