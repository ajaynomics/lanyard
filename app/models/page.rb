class Page < ApplicationRecord
  FORMATS = %w[ markdown html ].freeze
  BODY_LIMIT = 200_000
  TAGS = (ApplicationHelper::MARKDOWN_TAGS + %w[ textarea select option label button ]).freeze
  ATTRS = (ApplicationHelper::MARKDOWN_ATTRIBUTES + %w[ id name value placeholder selected readonly required rows cols for ]).freeze

  belongs_to :agent
  has_many :responses, dependent: :delete_all
  has_secure_token :token, length: 32
  normalizes :title, with: -> { it.squish }
  validates :title, presence: true, length: { maximum: 200 }, uniqueness: { scope: :agent_id }
  validates :body, presence: true, length: { maximum: BODY_LIMIT }
  validates :format, inclusion: FORMATS
  validate :not_refused

  # A workspace's refusal pattern; a slow one times out rather than holding the save.
  def self.refusal(pattern) = Regexp.new(pattern, timeout: 1)

  def self.find_by_token(t) = (find_by(token: t) if t.is_a?(String) && t.match?(/\A\w{24,64}\z/)) # tenancy-ok: token

  def url
    p, b = Rails.application.routes.url_helpers.page_path(token), DurableAssistants.config(:app, :url).to_s
    b.present? ? URI.join(b, p).to_s : p
  end

  def rendered_body
    h = format == "markdown" ? Markdown.to_html(body.to_s, options: { render: { unsafe: true }, extension: { table: true } }) : body.to_s
    # Fields named _method or authenticity_token would ride in our own form.
    ActionController::Base.helpers.sanitize(Loofah.html5_fragment(h).tap { it.css(*%w[ script style iframe [name^=_method] [name^=authenticity_token] ]).remove }.to_html, tags: TAGS, attributes: ATTRS)
  end

  private
    # The workspace's patterns, one a line; a pattern that won't compile refuses every page.
    def not_refused
      agent&.workspace&.page_refusals.to_s.lines.map(&:strip).compact_blank.each do |pattern|
        found = Page.refusal(pattern).match(body.to_s) # one bounded match per pattern
        errors.add(:body, "line #{body[0...found.begin(0)].count("\n") + 1} matches refused pattern #{pattern}") if found
      rescue RegexpError # Regexp::TimeoutError too
        errors.add(:body, "can't be checked: refused pattern #{pattern} is invalid or too slow")
      end
    end
end
