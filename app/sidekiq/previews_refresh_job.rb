class PreviewsRefreshJob < JobBase
  def perform(preview_id)
    preview = Preview.find(preview_id)
    reporter = PreviewGithubReporter.new(preview)

    reporter.refreshing!
    PreviewRefresher.new(preview).refresh!
    reporter.refreshed!
  end
end
