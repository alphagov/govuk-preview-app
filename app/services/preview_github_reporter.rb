# Shows a preview on the pull request it was created for, as a GitHub
# deployment: in progress while it builds or refreshes, then linking to the
# preview once it's ready, or saying why it couldn't be. The jobs that
# build, refresh and destroy previews call it either side of their work -
# see PreviewsCreateJob, PreviewsRefreshJob and PreviewsDestroyJob.
#
# Does nothing for a preview that wasn't created from a pull request, or
# while there's no PREVIEW_APP_GITHUB_DEPLOY_TOKEN (e.g. locally). And
# GitHub being down, or the token being wrong, must never fail a build - so
# an error is reported (to Sentry) rather than raised.
class PreviewGithubReporter
  # GitHub truncates, or refuses, anything longer.
  MAX_DESCRIPTION_LENGTH = 140

  attr_reader :preview

  def initialize(preview, client: nil)
    @preview = preview
    @client = client
  end

  # About to build it. A retried build carries on with its deployment.
  def building!
    return unless reporting?

    guarded do
      create_deployment! unless preview.github_deployment_id
      post_status(preview.github_deployment_id, "in_progress", "Building the preview")
    end
  end

  def built!
    return unless reporting?

    guarded do
      preview.reload
      if preview.running?
        post_status(preview.github_deployment_id, "success", "The preview is ready", environment_url: preview.url)
      elsif preview.failed?
        post_status(preview.github_deployment_id, "failure", preview.status_message)
      end
    end
  end

  # About to refresh it onto the branch's latest image. Each refresh is a new
  # deployment (of the new commit), so the old one can be retired once it's
  # done - or left as it was, still the version that's running, if it isn't.
  def refreshing!
    return unless reporting? && preview.running?

    guarded do
      previous_deployment_id = preview.github_deployment_id
      create_deployment!
      @previous_deployment_id = previous_deployment_id
      @refreshing = true
      post_status(preview.github_deployment_id, "in_progress", "Refreshing the preview")
    end
  end

  def refreshed!
    return unless @refreshing

    guarded do
      preview.reload
      if preview.running? && preview.status_message.blank?
        post_status(preview.github_deployment_id, "success", "The preview is ready", environment_url: preview.url)
        post_status(@previous_deployment_id, "inactive", "Replaced by a newer deployment")
      elsif preview.running? || preview.failed?
        post_status(preview.github_deployment_id, "failure", preview.status_message.presence || "The refresh failed")
      end
    end
  end

  # About to destroy it - while there's still a record of its deployment.
  def removed!
    return unless reporting?

    guarded { post_status(preview.github_deployment_id, "inactive", "The preview has been removed") }
  end

private

  def reporting?
    GithubDeployments.configured? && preview.github_repo.present? && preview.github_pr_number.present?
  end

  def client
    @client ||= GithubDeployments.new
  end

  # The environment is named for the preview, which is what the pull request
  # shows.
  def create_deployment!
    id = client.create_deployment(
      repo: preview.github_repo,
      ref: preview.branch,
      environment: preview.slug,
      description: "Preview of PR #{preview.github_pr_number}",
    )
    # update_column, not update! - as for a preview that's always deletable,
    # this must work even if its app has since left the manifest.
    preview.update_column(:github_deployment_id, id)
  end

  def post_status(deployment_id, state, description, environment_url: nil)
    return unless deployment_id

    client.create_status(
      repo: preview.github_repo,
      deployment_id:,
      state:,
      description: description.to_s.truncate(MAX_DESCRIPTION_LENGTH),
      **{ environment_url: }.compact,
    )
  end

  def guarded
    yield
  rescue GithubDeployments::Error => e
    Rails.logger.warn("PreviewGithubReporter: #{e.message}")
    GovukError.notify(e)
  rescue ActiveRecord::RecordNotFound
    # Deleted while we were working - nothing left to report on.
    nil
  end
end
