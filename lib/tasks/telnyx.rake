# Telnyx upkeep the operator runs.
#
#   bin/rails telnyx:profiles [CONFIRM=yes]
#   bin/rails telnyx:register [CONFIRM=yes]
#   bin/rails telnyx:campaign_payload BRAND_ID=...
namespace :telnyx do
  # Each Telnyx pool number without a messaging profile of its own gets one
  # (Telnyx.give_profile), kept on a TelnyxNumber row with registered_at nil, so
  # a rerun skips it and an agent can take the number immediately before 10DLC
  # approval. A number Telnyx refused keeps no row: the rest are still tried,
  # then the run fails, naming it. Says what it would do unless CONFIRM=yes.
  desc "Give each Telnyx pool number a messaging profile of its own; a dry run unless CONFIRM=yes"
  task profiles: :environment do
    write = ENV["CONFIRM"] == "yes"
    refused = []
    DurableAssistants::Telnyx.pool.each do |number|
      if TelnyxNumber.exists?(number:)
        puts "#{number}: has its profile already"
      elsif write
        profile = DurableAssistants::Telnyx.give_profile(number)
        TelnyxNumber.create!(number:, messaging_profile_id: profile)
        puts "#{number}: given profile #{profile}"
      else
        puts "#{number}: would give it a profile of its own (CONFIRM=yes gives it)"
      end
    rescue DurableAssistants::Carrier::Error => error
      refused << number
      puts "#{number}: refused: #{error.message}"
    end
    abort "Telnyx refused #{refused.to_sentence}, which #{refused.one? ? "has" : "have"} no profile of #{refused.one? ? "its" : "their"} own, so no agent takes #{refused.one? ? "it" : "them"}. Fix it in Telnyx and run this again." if refused.any?
  end

  # Attaches each profiled Telnyx pool number not yet registered onto the install's
  # 10DLC campaign (TELNYX__CAMPAIGN_ID) and stamps registered_at so outbound texts
  # and confirmation codes turn on with no deploy. Dry run unless CONFIRM=yes.
  desc "Register each profiled Telnyx pool number on the install's 10DLC campaign; a dry run unless CONFIRM=yes"
  task register: :environment do
    write = ENV["CONFIRM"] == "yes"
    refused = []
    DurableAssistants::Telnyx.pool.each do |number|
      row = TelnyxNumber.find_by(number:)
      if row.nil?
        puts "#{number}: has no profile yet (run bin/rails telnyx:profiles CONFIRM=yes first)"
      elsif row.registered_at.present?
        puts "#{number}: registered on campaign already"
      elsif write
        DurableAssistants::Telnyx.register_on_campaign(number)
        row.update!(registered_at: Time.current)
        puts "#{number}: registered on campaign"
      else
        puts "#{number}: would register on campaign (CONFIRM=yes registers it)"
      end
    rescue DurableAssistants::Carrier::Error => error
      refused << number
      puts "#{number}: refused: #{error.message}"
    end
    abort "Telnyx refused campaign registration for #{refused.to_sentence}. Fix it in Telnyx and run this again." if refused.any?
  end

  # The 10DLC campaign filing for BRAND_ID, from the app's live words (Telnyx::CampaignPayload),
  # printed as JSON to submit as it is. It asks Telnyx nothing and carries no key. Built with the
  # process's stdout pointed at stderr, so `> filing.json` keeps the filing alone: a log line
  # (production logs to STDOUT), a warning or a stray write while it builds goes to stderr.
  desc "Print the 10DLC campaign filing for BRAND_ID as JSON, from the app's live words; sends nothing"
  task campaign_payload: :environment do
    kept = STDOUT.dup
    begin
      STDOUT.flush
      STDOUT.reopen(STDERR)
      filing = Telnyx::CampaignPayload.new(brand_id: ENV["BRAND_ID"]).to_json
    ensure
      STDOUT.flush
      STDOUT.reopen(kept)
      kept.close
    end
    puts filing
  rescue ArgumentError => error
    abort "Nothing printed: #{error.message}."
  end
end
