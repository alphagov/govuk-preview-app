require "rails_helper"

RSpec.describe PreviewsWakeJob do
  let(:sleeper) { instance_double(PreviewSleeper, wake!: nil) }
  let(:refresher) { instance_double(PreviewRefresher, refresh_again_if_stale!: nil) }
  let(:calls) { [] }

  before do
    allow(PreviewSleeper).to receive(:new).and_return(sleeper)
    allow(PreviewRefresher).to receive(:new).and_return(refresher)
    allow(sleeper).to receive(:wake!) { calls << :woken }
    allow(refresher).to receive(:refresh_again_if_stale!) { calls << :checked_whether_stale }
  end

  %w[sleeping waking].each do |status|
    it "wakes a #{status} preview, then refreshes it if its branch was pushed to while it slept" do
      preview = create(:preview, app_name: "frontend", branch: "my-branch", status:)

      described_class.new.perform(preview.id)

      expect(PreviewSleeper).to have_received(:new).with(preview)
      expect(PreviewRefresher).to have_received(:new).with(preview)
      expect(calls).to eq(%i[woken checked_whether_stale])
    end
  end

  it "leaves a preview that's neither asleep nor waking alone" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch", status: :running)

    described_class.new.perform(preview.id)

    expect(calls).to be_empty
  end
end
