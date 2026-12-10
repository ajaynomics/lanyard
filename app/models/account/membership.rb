class Account::Membership < ApplicationRecord
  belongs_to :account
  belongs_to :user

  enum :role, %w[ owner member ].index_by(&:itself), validate: true
end
