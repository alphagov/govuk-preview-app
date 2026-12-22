# Keeps a preview in step with a pull request, from GitHub's `pull_request`
# webhook event: one is created when the PR is ready for review, refreshed
# when its branch is pushed to, and torn down when the PR is closed (merged
# or not). The same things the previews page does by hand - see
# PreviewsController - recorded as automatic events.
#
# Only a core stack (the default) is previewed, and only for the app whose
# manifest entry has `create_preview_on_pr_open` (see config/govuk_apps.yml),
# and only for PRs from a branch of its repository itself: a preview runs the
# branch's code, so a fork's must never get one.
#
# GitHub redelivers on request and may deliver out of order, so every step is
# a no-op if it's already been done. Returns what it did, or nil if nothing.
class GithubPullRequestHandler
  def initialize(payload)
    @payload = payload
  end

  def handle!
    return unless app_name && from_same_repository?

    case payload["action"]
    when "opened", "reopened", "ready_for_review"
      create_preview
    when "synchronize"
      push_to_branch
    when "closed"
      destroy_preview
    end
  end

private

  attr_reader :payload

  # The app that has previews of this repository's pull requests enabled.
  def app_name
    repo_name = payload.dig("repository", "full_name")
    GovukApps.all.find { |app| app.create_preview_on_pr_open && app.repo_name == repo_name }&.name
  end

  def pull_request
    payload["pull_request"]
  end

  def branch
    pull_request.dig("head", "ref")
  end

  def from_same_repository?
    pull_request.dig("head", "repo", "full_name") == payload.dig("repository", "full_name")
  end

  # Never a dependency of some other preview, which only its parent manages.
  def existing_preview
    Preview.find_by(app_name:, branch:, parent_id: nil)
  end

  # A draft isn't ready for anyone to look at yet - wait for
  # `ready_for_review`.
  def create_preview
    return if pull_request["draft"] || existing_preview

    preview = Preview.create!(
      app_name:,
      branch:,
      last_interacted_at: Time.current,
      github_repo: payload.dig("repository", "full_name"),
      github_pr_number: pull_request["number"],
    )
    Event.record!(:created, preview, automatic: true)
    PreviewsCreateJob.perform_async(preview.id)
    :created
  end

  def push_to_branch
    preview = existing_preview
    return create_preview unless preview

    if preview.running?
      PreviewsRefreshJob.perform_async(preview.id)
      :refreshed
    elsif preview.failed?
      # As PreviewsController#retry_build: carries on from where it stopped,
      # and finds the branch's latest image.
      preview.update!(status: :queued, status_message: nil)
      PreviewsCreateJob.perform_async(preview.id)
      :retried
    end
    # Any other preview is left alone, because there's nothing running to
    # refresh. But it still ends up on the branch's latest commit:
    #
    # - If it hasn't found its image yet (it's queued, or waiting for the
    #   image), ImageResolver looks up the branch's latest commit itself.
    # - If it has found its image, and is starting up, waking, or asleep, it
    #   carries on with the commit it started with. Once it's running again,
    #   it checks whether the branch has moved on since, and refreshes itself
    #   if so (see PreviewRefresher#refresh_again_if_stale!).
    # - If it's being deleted, it doesn't matter.
  end

  def destroy_preview
    preview = existing_preview
    return if preview.nil? || preview.stopping?

    preview.update_column(:status, :stopping)
    Event.record!(:deleted, preview, automatic: true)
    PreviewsDestroyJob.perform_async(preview.id)
    :destroyed
  end
end
