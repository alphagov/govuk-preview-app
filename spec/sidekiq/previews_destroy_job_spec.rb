require "rails_helper"

RSpec.describe PreviewsDestroyJob do
  it "delegates to PreviewDestroyer for the given preview" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch")
    destroyer = instance_double(PreviewDestroyer, destroy!: nil)
    allow(PreviewDestroyer).to receive(:new).with(preview).and_return(destroyer)

    described_class.new.perform(preview.id)

    expect(destroyer).to have_received(:destroy!)
  end

  it "reports to GitHub before the preview is destroyed, while there's still a record of its deployment" do
    preview = create(:preview, app_name: "frontend", branch: "my-branch")
    destroyer = instance_double(PreviewDestroyer, destroy!: nil)
    allow(PreviewDestroyer).to receive(:new).with(preview).and_return(destroyer)
    reporter = instance_double(PreviewGithubReporter, removed!: nil)
    allow(PreviewGithubReporter).to receive(:new).with(preview).and_return(reporter)

    described_class.new.perform(preview.id)

    expect(reporter).to have_received(:removed!).ordered
    expect(destroyer).to have_received(:destroy!).ordered
  end
end
