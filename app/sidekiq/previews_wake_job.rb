class PreviewsWakeJob < JobBase
  def perform(preview_id)
    preview = Preview.find(preview_id)
    return unless preview.sleeping? || preview.waking?

    PreviewSleeper.new(preview).wake!
    PreviewRefresher.new(preview).refresh_again_if_stale!
  end
end
