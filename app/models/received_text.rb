# A text an agent has claimed, by voip.ms's id (Agent::IncomingText#helped).
class ReceivedText < ApplicationRecord
  belongs_to :agent
end
