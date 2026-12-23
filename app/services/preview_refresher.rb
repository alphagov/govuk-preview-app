# Moves a running top-level preview onto its branch's latest image - e.g.
# after a push to the branch - without rebuilding its stack: PreviewBuilder
# migrates its database and restarts just its own pods on the new image
# (see PreviewBuilder#reconfigure!). Its dependencies, databases and
# everything published into them are kept as they are, and so is the old
# version, still running, if the new image never appears.
class PreviewRefresher
  REFRESHING = "Refreshing…".freeze

  attr_reader :root

  def initialize(root)
    @root = root
  end

  def refresh!
    return unless root.running?

    root.update!(status_message: REFRESHING)
    begin
      image = ImageResolver.new(GovukApps.find(root.app_name), root.branch).resolve!
    rescue ImageResolver::ImageError => e
      root.update!(status_message: "Couldn't refresh: #{e.message}".truncate(255))
      return
    end

    PreviewBuilder.new(root, image:).build!
    root.update!(status_message: nil) if root.reload.running?
  end

  def refresh_again_if_stale!
    PreviewsRefreshJob.perform_async(root.id) if stale?
  end

private

  def stale?
    # Only do the staleness check on Pull Request previews, which need to be kept in sync with pushes
    return false unless root.github_pr_number && root.reload.running? && root.status_message.blank?

    app = GovukApps.find(root.app_name)
    return false unless app

    !ImageResolver.new(app, root.branch).latest_image?(KubernetesRunner.new(root).current_image)
  rescue ActiveRecord::RecordNotFound
    false
  rescue StandardError => e
    Rails.logger.warn("PreviewRefresher: couldn't check whether #{root.slug} is stale: #{e.message}")
    GovukError.notify(e)
    false
  end
end
