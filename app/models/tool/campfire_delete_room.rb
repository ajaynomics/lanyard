# Clearing up the rooms agents made: the coordinator's alone, so off unless
# switched on for the agent. Campfire can't merge rooms; merging is posting
# what matters in the room that stays, then deleting this one. A room open to
# everyone, the main one among them, is refused: only a person deletes it.
# Any other room goes only once a person allows it, every time, never
# "Always", unless the workspace approves everything.
class Tool::CampfireDeleteRoom < Tool
  include Tool::DeletePreview

  FALLBACK_TITLE = "Delete this Campfire room?".freeze

  description "Delete a Campfire room and every message in it, when its topic is done or merged into another. " \
    "First post in the room that stays what was decided and what is still open. The main room can't be deleted."
  argument :room, :integer, minimum: 1, description: "The room's number, as campfire_rooms lists it."
  effect :external
  asks :approval, every_time: true

  def permitted? = agent.campfire_bot.present? && agent.campfire.admin?
  def approval_title(_arguments) = invocation.preview&.dig("title") || FALLBACK_TITLE
  def self_serve_title(_arguments) = approval_title(_arguments)

  def preview
    name = room_name(arguments["room"])
    if name.blank?
      Tool::DeletePreview.unavailable(title: FALLBACK_TITLE, message: "Couldn’t read this Campfire room, so its details aren’t shown.")
    else
      Tool::DeletePreview.found(title: Tool::DeletePreview.quoted("Delete", name, fallback: "Delete this Campfire room"), fields: { "Room" => name })
    end
  end

  def call(room:)
    agent.campfire.admin.delete_room(room)
    agent.workspace.agents.includes(:campfire_bot).filter_map(&:campfire_bot).each { it.forget(room) }
    { deleted: true, room: room }
  rescue DurableAssistants::Campfire::Error => error
    raise Refusal, error.message
  end

  private
    def room_name(room)
      return unless room.present? && permitted?

      bot = agent.campfire_bot
      bot.rooms[room.to_s]&.squish.presence || agent.campfire.admin.rooms_of(bot.confirmed_campfire_id)[room.to_i]&.squish.presence
    rescue DurableAssistants::Campfire::Error => error
      Rails.error.report(RuntimeError.new("Campfire room preview lookup failed (#{error.class.name})"), handled: true, context: { agent_id: agent.id })
      nil
    end
end
