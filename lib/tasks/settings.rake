namespace :settings do
  # For a deploy hook: an install's env names no setting the app reads nowhere.
  desc "List SERVICE__KEY names in env that no setting reads, failing if there are any"
  task check: :environment do
    unknown = DurableAssistants.unknown_settings(ENV.to_h)
    unknown.each { puts "#{it} is no setting this app reads (.env.example)" }
    exit 1 if unknown.any?
  end
end
