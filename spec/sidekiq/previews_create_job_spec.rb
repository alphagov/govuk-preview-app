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
end
