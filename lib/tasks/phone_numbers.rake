# Phone number upkeep the operator runs.
#
#   bin/rails phone_numbers:reset_sms_callbacks [CONFIRM=yes]
namespace :phone_numbers do
  # Sets each agent's number's text callback to the install's current one
  # (PhoneNumberOrder.sms_callback), as a new number's is set, so numbers held
  # before it carried the text's words carry them too. Says what it would do
  # unless CONFIRM=yes.
  desc "Set every agent's number's text callback to the install's current one; a dry run unless CONFIRM=yes"
  task reset_sms_callbacks: :environment do
    callback = PhoneNumberOrder.sms_callback or abort "Set VOIPMS__SMS_TOKEN (32 characters or more) and APP__URL first"
    write = ENV["CONFIRM"] == "yes"
    Agent.where.not(phone_number: nil).order(:id).each do |agent| # tenancy-ok: the install's own voip.ms numbers, across every workspace
      if write
        DurableAssistants::Voipms.enable_sms(agent.phone_number, callback:)
        puts "Agent #{agent.id}, #{agent.phone_number}: its text callback is set"
      else
        puts "Agent #{agent.id}, #{agent.phone_number}: would set its text callback (CONFIRM=yes sets it)"
      end
    rescue DurableAssistants::Voipms::Error => error
      puts "Agent #{agent.id}, #{agent.phone_number}: skipped: #{error.message}"
    end
  end
end

# Makes spares of the numbers named in NUMBERS=, each on the voip.ms account,
# not ordered here and no agent's (PhoneNumberOrder.unadoptable); any other is
# skipped. Lists them; adopts only with CONFIRM=yes. Never buys.
#
#   bin/rails phone_pool:adopt NUMBERS=4165550100,4165550101
#   bin/rails phone_pool:adopt NUMBERS=4165550100,4165550101 CONFIRM=yes
namespace :phone_pool do
  desc "List (or, with CONFIRM=yes, adopt as spares) the voip.ms numbers named in NUMBERS="
  task adopt: :environment do
    numbers = ENV["NUMBERS"].to_s.split(",").map(&:strip).compact_blank
    abort "Name the numbers to adopt: NUMBERS=4165550100,4165550101" if numbers.empty?

    apply, listed = ENV["CONFIRM"] == "yes", DurableAssistants::Voipms.account_numbers
    numbers.each do |number|
      reason = PhoneNumberOrder.unadoptable(number, listed)
      next puts "Skipped #{number}: #{reason}" if reason

      PhoneNumberOrder.create!(number:, state: "spare") if apply
      puts "#{apply ? "Adopted" : "Would adopt"} #{number}"
    end
    puts "Run again with CONFIRM=yes to adopt them." unless apply
  end

  # The inverse of adopt: takes the spares named out of the pool for good
  # (PhoneNumberOrder.release), so take_spare never gives them out, such as a
  # call box's lines. Every one named must be a spare and no agent's, or none
  # changes. Lists them first; releases only with CONFIRM=yes. Deletes no row;
  # each keeps who released it (BY=, else the shell's user), when, and why
  # (REASON=, else "call box").
  #
  #   bin/rails phone_pool:release NUMBERS=4165550100,4165550101
  #   bin/rails phone_pool:release NUMBERS=4165550100,4165550101 CONFIRM=yes BY=alice REASON="call box"
  desc "List (or, with CONFIRM=yes, take out of the spare pool for good) the spares named in NUMBERS="
  task release: :environment do
    numbers = ENV["NUMBERS"].to_s.split(",").map(&:strip).compact_blank.uniq
    abort "Name the numbers to release: NUMBERS=4165550100,4165550101" if numbers.empty?

    refused = numbers.filter_map { |number| (reason = PhoneNumberOrder.unreleasable(number)) && "#{number} (#{reason})" }
    abort "Nothing was released. Refused: #{refused.join("; ")}" if refused.any?

    apply = ENV["CONFIRM"] == "yes"
    numbers.each { puts "#{apply ? "Releasing" : "Would release"} #{it} (spare, order #{PhoneNumberOrder.spare_with(it).id})" }
    next puts "Run again with CONFIRM=yes to release them." unless apply

    by, reason = ENV["BY"].presence || ENV["USER"].presence || "unknown", ENV["REASON"].presence || "call box"
    PhoneNumberOrder.release(numbers, detail: "released by #{by} at #{Time.current.utc.iso8601}: #{reason}")
    puts "Released #{numbers.size} #{"number".pluralize(numbers.size)}: take_spare never gives them out."
  end
end
