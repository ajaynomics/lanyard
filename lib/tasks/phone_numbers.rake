# Phone number upkeep the operator runs.
#
#   bin/rails phone_numbers:settle_unknown
#   bin/rails phone_numbers:reset_sms_callbacks [CONFIRM=yes]
namespace :phone_numbers do
  # Settles every phone number order left "unknown" by a buy that timed out
  # before orders settled themselves (PhoneNumberOrderSettleJob). Run once after
  # that deploy; it only asks voip.ms what the account lists, never buys.
  desc "Settle every unknown phone number order by asking voip.ms whether it has the number"
  task settle_unknown: :environment do
    PhoneNumberOrder.unknown.find_each do |order| # tenancy-ok: the install's own voip.ms orders, across every workspace
      PhoneNumberOrderSettleJob.perform_later(order)
      puts "Order #{order.id} (agent #{order.agent_id}) will be settled."
    end
  end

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
end
