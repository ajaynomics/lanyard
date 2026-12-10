module Sidecar
  # The image a conversation's Sprite runs, as the Sprites platform recorded
  # it, said by the sidecar whenever it makes or starts that Sprite
  # (Conversation::SpriteImage).
  class SpriteImagesController < PrivateController
    def create
      image = request.request_parameters["image"]
      raise ActionController::BadRequest unless image.is_a?(String) && image.match?(Conversation::SpriteImage::NAME)

      conversation.record_sprite_image(image)
      head :no_content
    end
  end
end
