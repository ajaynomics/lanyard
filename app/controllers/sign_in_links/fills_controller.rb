# The one submit of a link for someone outside (SignInLink#fill): what was
# typed, security answers too, goes from this request to the vault, inside
# it, so it is never in a job's arguments, a row, the log or the thread.
# Attached files are sealed in the link's row. The link is used up before
# the write; a failed write says so and can't be tried again through it.
class SignInLinks::FillsController < ApplicationController
  # Counted before the link is looked up, so unknown tokens count too.
  rate_limit to: 10, within: 1.minute, name: "sign_in_link_fills"
  include SignInLinkVisited
  # A page that sends no referrer posts its form with Origin "null", which
  # Rails' origin check refuses outright. Its check of the browser's own
  # Sec-Fetch-Site still turns away a post from another site.
  self.forgery_protection_origin_check = false

  def create
    return refused unless @link.open?
    fields = params.expect(sign_in: [ :username, :password, :account, answers: [ %i[ question answer ] ], files: [] ])
    answers = answers_in(fields[:answers])
    files = Array(fields[:files]).select { it.respond_to?(:original_filename) }
    @alert = if fields.values_at(:username, :password).any?(&:blank?) then "Type the username and password."
    elsif answers.any? { it.values.any?(&:blank?) } then "Type an answer for each question, or leave both blank."
    elsif answers.size > SignInLink::MOST_ANSWERS then "Type up to #{SignInLink::MOST_ANSWERS} questions."
    else SignInLink.files_refusal(files)
    end
    return render "sign_in_links/show", status: :unprocessable_entity if @alert

    case @link.fill(username: fields[:username], password: fields[:password], account: fields[:account], answers:, files:)
    when "filled" then render :filled
    when "failed" then render :failed, status: :bad_gateway
    else refused
    end
  end

  private
    # Each question and its answer, one line each; a row left blank is none.
    def answers_in(rows)
      rows = rows.respond_to?(:each_value) ? rows.each_value.to_a : Array(rows)
      rows.map { { question: it[:question].to_s.squish, answer: it[:answer].to_s.squish } }.reject { it.values.all?(&:blank?) }
    end
end
