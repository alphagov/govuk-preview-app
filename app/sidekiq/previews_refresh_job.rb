class PreviewsRefreshJob < JobBase
  def perform(preview_id)
    preview = Preview.find(preview_id)
    reporter = PreviewGithubReporter.new(preview)
    refresher = PreviewRefresher.new(preview)

    reporter.refreshing!
    refresher.refresh!
    reporter.refreshed!
    refresher.refresh_again_if_stale!
  end
end
