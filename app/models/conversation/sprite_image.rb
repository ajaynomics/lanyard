# The image the conversation's own Sprite runs, as the Sprites platform
# recorded it when it made that Sprite. The agent's computer is a template and
# each conversation's Sprite is made from whatever image the install ran then,
# so this, not Computer#image, is what the Sprite has (`Computer::SpriteRefresh`).
# The sidecar says it whenever it makes or starts the Sprite, so a remade one
# says its new image on its first start. The backfill
# (`bin/rails computers:images`) covers the rest: a Sprite not started since,
# and the one an SSH computer keeps for its screen, which the sidecar never wakes.
module Conversation::SpriteImage
  extend ActiveSupport::Concern

  # An image reference: registry, path, tag or digest.
  NAME = %r{\A[\w./:@-]{1,255}\z}

  # Threads whose Sprite has started, by the image the sidecar said it runs.
  included do
    scope :with_sprite_image, -> { where.not(sprite_image: nil) }
  end

  def record_sprite_image(image)
    update!(sprite_image: image) unless image == sprite_image
  end

  # Records it from the platform's record through the sidecar's lookup,
  # which wakes nothing. One with no Sprite there keeps what it had.
  # Says whether it learned one; raises when the sidecar can't say.
  def look_up_sprite_image
    image = client.computer(access, durable_id, **agent.computer.sidecar_target)["image"]
    return false unless image.is_a?(String) && image.match?(NAME)

    record_sprite_image(image)
    true
  end
end
