class PreviewsCreateJob < JobBase
  def perform(preview_id)
    preview = Preview.find(preview_id)
    reporter = PreviewGithubReporter.new(preview)

    reporter.building!
    PreviewBuilder.new(preview).build!
    reporter.built!
    PreviewRefresher.new(preview).refresh_again_if_stale!
  end
end
