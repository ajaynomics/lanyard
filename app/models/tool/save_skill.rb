# How an agent adds or changes one of its own skills (docs/skills.md), from a
# folder on its computer: the sidecar reads the files the call names
# (Tool.reads_files), and they are checked as an upload's are (Skill::Folder).
# A skill it reads is part of its instructions, so this asks where changing
# them would (Tool::SelfEdit); the card holds to the files' bytes.
class Tool::SaveSkill < Tool
  description "Add one of your skills, or replace one of yours with a new version, from a folder on your computer: " \
    "its SKILL.md (frontmatter with name and description, then the instructions) and any files beside it. " \
    "It follows the rule for changing your instructions: it may ask for approval first."
  argument :name, :string, pattern: "^[a-z0-9]+(-[a-z0-9]+)*$", max_length: 64,
    description: "The skill's name, as its SKILL.md's frontmatter gives it."
  argument :files, :array, min_items: 1, max_items: Skill::Folder::FILES + 1, unique_items: true,
    items: { type: "string", minLength: 1, maxLength: 1_024 },
    description: "Paths on your computer: the folder's SKILL.md, and each file beside it to keep with the skill."
  reads_files :files, each: -> { Skill::Folder::FILE_BYTES }, total: -> { Skill::Folder::BYTES }
  include Tool::SelfEdit

  STALE = "Nothing was saved: this call wasn't approved."

  def approval_title(arguments) = "Save #{agent}’s #{arguments["name"]} skill?"

  def previews? = true

  def preview
    entries = folder.entries
    { "skill" => arguments["name"], "files" => entries.map { "#{it.path} (#{ActiveSupport::NumberHelper.number_to_human_size(it.size)})" },
      "digest" => Digest::SHA256.hexdigest(entries.map { [ it.path, Digest::SHA256.hexdigest(it.content) ] }.to_json) }
  end

  def details(_arguments) = invocation.preview&.slice("skill", "files")

  def refusal
    named = Skill.from_markdown(folder.markdown).name
    "That SKILL.md is called #{named.presence || "nothing"}, not #{arguments["name"]}." unless named == arguments["name"]
  rescue Refusal => problem
    problem.message
  end

  def call(name:, **)
    allowed!(STALE)
    skill = agent.skills.find_or_initialize_by(name: name)
    skill.take_from_agent(folder)
    skill.save!
    { skill: name, saved: true }
  rescue ActiveRecord::RecordInvalid => invalid
    raise Refusal, invalid.record.errors.full_messages.to_sentence
  end

  private
    # The files as one folder: the SKILL.md named, and the rest inside its folder.
    def folder
      @folder ||= begin
        paths = arguments["files"].to_a
        markdown = paths.select { File.basename(it) == Skill::Folder::MARKDOWN }
        raise Refusal, "List the folder's SKILL.md exactly once among the files." unless markdown.one?
        root = File.dirname(markdown.sole)
        read = invocation.uploads.where(path: paths).includes(file_attachment: :blob).index_by(&:path)
        Skill::Folder.new(paths.map do |path|
          raise Refusal, "#{path} isn't in #{root}, beside SKILL.md." unless path.start_with?("#{root}/")
          raise Refusal, "#{path} wasn't read from your computer, so nothing was saved." unless read[path]
          Skill::Folder::Entry.new(path.delete_prefix("#{root}/"), read[path].file.download.b, false)
        end)
      rescue Skill::Folder::Invalid => invalid
        raise Refusal, invalid.message
      end
    end
end
