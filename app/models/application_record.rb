class ApplicationRecord < ActiveRecord::Base
  include EncryptsContent

  primary_abstract_class
end
