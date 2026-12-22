# Nightly Sprite image refresh across every eligible computer, one at a time
# (config/recurring.yml), deliberately global.
class SpriteRefreshJob < ApplicationJob
  limits_concurrency key: "sprite_refresh"

  def perform
    unpulled = { image: nil, seen: false, count: 0 }
    Computer.where(provider: %w[ sprites ssh configured_ssh ]).order(:id).find_each do |computer| # tenancy-ok: the nightly refresh covers every computer's Sprites one at a time
      computer.refresh_image(unpulled: unpulled)
    end
    Computer::SpriteRefresh.report_unpulled(unpulled)
  end
end
