class PreviewsDestroyJob < JobBase
  def perform(preview_id)
    preview = Preview.find(preview_id)

    PreviewGithubReporter.new(preview).removed!
    PreviewDestroyer.new(preview).destroy!
  end
end
