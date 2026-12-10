class Account < ApplicationRecord
  has_many :workspaces, inverse_of: :account
  has_many :memberships, dependent: :delete_all
  has_many :users, through: :memberships

  validates :name, presence: true
end
