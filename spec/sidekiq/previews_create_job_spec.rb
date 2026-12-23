require "rails_helper"

RSpec.describe PreviewsCreateJob do
  it "delegates to PreviewBuilder for the given preview" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch")
    builder = instance_double(PreviewBuilder, build!: nil)
    allow(PreviewBuilder).to receive(:new).with(preview).and_return(builder)

    described_class.new.perform(preview.id)

    expect(builder).to have_received(:build!)
  end

  it "reports to GitHub before the build starts, and again once it's finished" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch")
    builder = instance_double(PreviewBuilder, build!: nil)
    allow(PreviewBuilder).to receive(:new).with(preview).and_return(builder)
    reporter = instance_double(PreviewGithubReporter, building!: nil, built!: nil)
    allow(PreviewGithubReporter).to receive(:new).with(preview).and_return(reporter)

    described_class.new.perform(preview.id)

    expect(reporter).to have_received(:building!).ordered
    expect(builder).to have_received(:build!).ordered
    expect(reporter).to have_received(:built!).ordered
  end

  it "refreshes it once it's built, if its branch was pushed to while it was starting up" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch")
    builder = instance_double(PreviewBuilder, build!: nil)
    allow(PreviewBuilder).to receive(:new).with(preview).and_return(builder)
    refresher = instance_double(PreviewRefresher, refresh_again_if_stale!: nil)
    allow(PreviewRefresher).to receive(:new).with(preview).and_return(refresher)

    described_class.new.perform(preview.id)

    expect(builder).to have_received(:build!).ordered
    expect(refresher).to have_received(:refresh_again_if_stale!).ordered
  end
end
