module Workspace::ToolSwitches
  extend ActiveSupport::Concern

  included do
    validate :asks_every_names_are_supported
  end

  def tool_off?(name) = !name.in?(Tool::Catalog::ROUTINES) && (disabled_tools.include?(name) || fixed_tool_off_source(name).present?)
  def asks_every?(name) = asks_every.include?(name)

  def tool_switch_names
    (Tool::Catalog.built_ins.map(&:tool_name) | mcp_servers.flat_map { it.listed_tools.map(&:tool_name) } | disabled_tools) - Tool::Catalog::ROUTINES
  end

  def fixed_tool_off_source(name)
    "this self-serve workspace" if self_serve? && Tool::Catalog.self_serve_off(self).include?(name)
  end

  def tool_off_source(name) = fixed_tool_off_source(name) || (to_s if disabled_tools.include?(name))

  def asks_every_source(name) = (to_s if asks_every?(name))

  private
    def asks_every_names_are_supported
      unless asks_every.is_a?(Array) && (asks_every - Tool::AsksEverySend::SETTINGS.keys).empty?
        errors.add(:asks_every, "must list only email, text, iMessage and Concourse sends")
      end
    end
end
