# Load .herb.yml from Rails.root so template compilation does not depend on pwd.
ActiveSupport.on_load(:action_view) do
  require "herb"
  Herb.configure(Rails.root)
end
