# The lowest image an install lets a computer's Sprites run
# (PI_DURABLE__COMPUTER_IMAGE_FLOOR). An image is tagged with its commit, and
# commits have no order the app can read, so "below the floor" means "not on
# the list": the floor and each later image the operator names, plus the
# image new Sprites get now, which can't be older than the floor. An image
# nobody recorded is below it.
class Computer::ImageFloor
  def self.current = new(DurableAssistants.config(:pi_durable, :computer_image_floor, default: []), Computer.current_image)

  def initialize(images, current)
    @allowed = [ *images, current ].compact_blank
    @set = images.any?
  end

  def below?(image) = @set && !@allowed.include?(image)
end
