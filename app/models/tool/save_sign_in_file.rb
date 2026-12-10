# A file someone attached to a sign-in link (SignInLink#files), saved on the
# agent's computer as a Telegram file is (Invocation#file?, agent/files.mjs):
# the call names the file, and the sidecar fetches its bytes once more
# (#download). The newest filled link of the agent's with that sign-in's
# name and file holds it; its bytes reach nothing else.
class Tool::SaveSignInFile < Tool
  description "Save a file someone attached when they filled a sign-in link you made with ask_outside_for_sign_in " \
    "on your computer, in ~/files, and say where. You were told its name when the link was filled."
  argument :name, :string, min_length: 1, max_length: 200, description: "The sign-in's name, as the link was made for."
  # Not `file`: Invocation#download_file passes the call's result as file:.
  argument :file_name, :string, min_length: 1, max_length: 200, description: "The file's name, as you were told it."

  def self.saves_file? = true

  def call(name:, file_name:)
    found = attached(name, file_name) or raise Refusal, "No file called #{file_name} was attached to the sign-in #{name}."
    { signIn: name, file: found.slice("name", "type", "size") }
  end

  # Its bytes, for the sidecar to save (Sidecar::FilesController).
  def download(name:, file_name:, **) = attached(name, file_name)&.then { Base64.strict_decode64(it["data"]) }

  private
    def attached(name, file)
      agent.sign_in_links.where(outcome: "filled").where.not(files: nil).order(id: :desc)
        .select { it.name.casecmp?(name) }.lazy.filter_map { it.file_named(file) }.first
    end
end
