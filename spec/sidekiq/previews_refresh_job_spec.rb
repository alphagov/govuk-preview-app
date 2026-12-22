require "rails_helper"

RSpec.describe PreviewsRefreshJob do
  it "delegates to PreviewRefresher for the given preview" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch", status: :running)
    refresher = instance_double(PreviewRefresher, refresh!: nil)
    allow(PreviewRefresher).to receive(:new).with(preview).and_return(refresher)

    described_class.new.perform(preview.id)

    expect(refresher).to have_received(:refresh!)
  end

  it "reports to GitHub before the refresh starts, and again once it's finished" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch", status: :running)
    refresher = instance_double(PreviewRefresher, refresh!: nil)
    allow(PreviewRefresher).to receive(:new).with(preview).and_return(refresher)
    reporter = instance_double(PreviewGithubReporter, refreshing!: nil, refreshed!: nil)
    allow(PreviewGithubReporter).to receive(:new).with(preview).and_return(reporter)

    described_class.new.perform(preview.id)

    expect(reporter).to have_received(:refreshing!).ordered
    expect(refresher).to have_received(:refresh!).ordered
    expect(reporter).to have_received(:refreshed!).ordered
  end
end
