# One saved state of a document. Never changed: a restore is a new version
# with an old one's words, so the history reads as what happened.
class Document::Version < ApplicationRecord
  encrypts_content :body

  AUTHORS = %w[ agent person ].freeze

  belongs_to :document, inverse_of: :versions

  validates :author, inclusion: { in: AUTHORS }
  validates :number, numericality: { only_integer: true, greater_than: 0 }
  validates :body, length: { maximum: Document::BODY_LIMIT }
  validate { errors.add(:body, "can’t be nil") if body.nil? }

  # Kept beside the body, so a list reads the length without the words.
  before_save { self.body_characters = body&.length }

  after_create_commit :show

  def by_person? = author == "person"

  private
    # Every page showing the document's canvas shows the new version as it
    # lands: its view only, never the box the person may be typing in, whose
    # Save then says the document moved on (Conversations::DocumentsController).
    # Each of the agent's threads is told where to fetch it, for that thread
    # (Conversations::Documents::ViewsController), rather than sent the whole
    # document, which the cable database would keep for every thread whether
    # or not one shows it.
    def show
      target = ActionView::RecordIdentifier.dom_id(document, :view)
      document.agent.conversations.each do |conversation|
        broadcast_action_to conversation, action: :refetch, target: target, render: false,
          attributes: { src: Rails.application.routes.url_helpers.conversation_document_view_path(conversation, document) }
      end
    end
end
