# How an agent puts away one of its own skills (docs/skills.md): archived, it
# is listed and read no more, and saving its name again brings it back
# (Tool::SaveSkill). Under the rule that changes its instructions (Tool::SelfEdit).
class Tool::ArchiveSkill < Tool
  description "Archive one of your skills: you stop seeing it, but it still counts toward your 32-skill limit. " \
    "It follows the rule for changing your instructions: it may ask for approval first. Saving a skill with the same name brings it back."
  argument :name, :string, pattern: "^[a-z0-9]+(-[a-z0-9]+)*$", max_length: 64, description: "The skill's name."
  include Tool::SelfEdit

  STALE = "Nothing was archived: this call wasn't approved."

  def approval_title(arguments) = "Archive #{agent}’s #{arguments["name"]} skill?"

  def refusal = ("You have no skill called #{arguments["name"]}." unless skill)

  def call(name:, **)
    allowed!(STALE)
    raise Refusal, refusal unless skill
    skill.update!(state: "archived")
    { skill: name, archived: true }
  end

  private
    def skill = @skill ||= agent.skills.find_by(name: arguments["name"])
end
