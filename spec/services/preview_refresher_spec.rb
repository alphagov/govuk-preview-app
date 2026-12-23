require "rails_helper"

RSpec.describe PreviewRefresher do
  let(:builder) { instance_double(PreviewBuilder, build!: nil) }
  let(:resolver) { instance_double(ImageResolver, resolve!: "ghcr.io/alphagov/govuk/whitehall:ddb8ad658f610fa0ccf7c92630a577ca0d004fe9") }
  let(:root) { create(:preview, app_name: "whitehall", branch: "my-branch", status: :running) }

  before do
    allow(ImageResolver).to receive(:new).and_return(resolver)
    allow(PreviewBuilder).to receive(:new).and_return(builder)
  end

  it "resolves its branch's latest image, then lets the builder move it onto that, keeping the rest of its stack" do
    described_class.new(root).refresh!

    expect(ImageResolver).to have_received(:new).with(GovukApps.find("whitehall"), "my-branch")
    expect(PreviewBuilder).to have_received(:new).with(root, image: "ghcr.io/alphagov/govuk/whitehall:ddb8ad658f610fa0ccf7c92630a577ca0d004fe9")
    expect(builder).to have_received(:build!)
    expect(root.reload).to have_attributes(status: "running", status_message: nil)
  end

  it "says it's refreshing while it waits for the image" do
    allow(resolver).to receive(:resolve!) do
      expect(root.reload.status_message).to eq(described_class::REFRESHING)
      "image"
    end

    described_class.new(root).refresh!
  end

  it "keeps running what it already has, saying why, when the new image never appears" do
    allow(resolver).to receive(:resolve!).and_raise(ImageResolver::ImageError, "No image was published")

    described_class.new(root).refresh!

    expect(root.reload).to have_attributes(status: "running", status_message: "Couldn't refresh: No image was published")
    expect(builder).not_to have_received(:build!)
  end

  it "does nothing to a preview that isn't running" do
    root.update!(status: :sleeping)

    described_class.new(root).refresh!

    expect(ImageResolver).not_to have_received(:new)
    expect(builder).not_to have_received(:build!)
  end

  # A push while a preview is starting up, or asleep, isn't acted on - there's
  # nothing running to refresh - so once it's settled, catch up.
  describe "#refresh_again_if_stale!" do
    let(:running_image) { "ghcr.io/alphagov/govuk/whitehall:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
    let(:runner) { instance_double(KubernetesRunner, current_image: running_image) }
    let(:root) do
      create(:preview, app_name: "whitehall", branch: "my-branch", status: :running, github_repo: "alphagov/whitehall", github_pr_number: 1)
    end

    before do
      allow(KubernetesRunner).to receive(:new).and_return(runner)
      allow(resolver).to receive(:latest_image?).and_return(false)
      allow(GovukError).to receive(:notify)
    end

    def refresh_jobs
      PreviewsRefreshJob.jobs.map { |job| job["args"].first }
    end

    it "refreshes a pull request's preview whose branch has been pushed to since its image was resolved" do
      described_class.new(root).refresh_again_if_stale!

      expect(ImageResolver).to have_received(:new).with(GovukApps.find("whitehall"), "my-branch")
      expect(resolver).to have_received(:latest_image?).with(running_image)
      expect(refresh_jobs).to eq([root.id])
    end

    it "leaves one that's running its branch's latest commit" do
      allow(resolver).to receive(:latest_image?).and_return(true)

      described_class.new(root).refresh_again_if_stale!

      expect(refresh_jobs).to be_empty
    end

    it "leaves one that wasn't created from a pull request, as nothing keeps those in step" do
      root.update!(github_repo: nil, github_pr_number: nil)

      described_class.new(root).refresh_again_if_stale!

      expect(ImageResolver).not_to have_received(:new)
      expect(refresh_jobs).to be_empty
    end

    %w[queued waiting_for_image starting sleeping waking stopping failed].each do |status|
      it "leaves one that's #{status}, as there's nothing running to refresh" do
        root.update!(status:)

        described_class.new(root).refresh_again_if_stale!

        expect(ImageResolver).not_to have_received(:new)
        expect(refresh_jobs).to be_empty
      end
    end

    it "leaves one that couldn't be refreshed, which would only try again, and fail again" do
      root.update!(status_message: "Couldn't refresh: No image was published")

      described_class.new(root).refresh_again_if_stale!

      expect(ImageResolver).not_to have_received(:new)
      expect(refresh_jobs).to be_empty
    end

    it "leaves one whose app has since left the manifest, without making a fuss" do
      allow(GovukApps).to receive(:find).with("whitehall").and_return(nil)

      described_class.new(root).refresh_again_if_stale!

      expect(GovukError).not_to have_received(:notify)
      expect(refresh_jobs).to be_empty
    end

    it "never fails the job it's called from if GitHub can't be asked - it reports it instead" do
      allow(resolver).to receive(:latest_image?).and_raise(ImageResolver::ImageError, "GitHub API error (500)")

      expect { described_class.new(root).refresh_again_if_stale! }.not_to raise_error

      expect(GovukError).to have_received(:notify).with(an_instance_of(ImageResolver::ImageError))
      expect(refresh_jobs).to be_empty
    end

    it "nor if Kubernetes can't be asked" do
      allow(runner).to receive(:current_image).and_raise(KubernetesApi::Error, "unreachable")

      expect { described_class.new(root).refresh_again_if_stale! }.not_to raise_error

      expect(GovukError).to have_received(:notify).with(an_instance_of(KubernetesApi::Error))
      expect(refresh_jobs).to be_empty
    end

    it "does nothing if the preview has been deleted meanwhile" do
      refresher = described_class.new(root)
      Preview.find(root.id).destroy!

      expect { refresher.refresh_again_if_stale! }.not_to raise_error

      expect(GovukError).not_to have_received(:notify)
      expect(refresh_jobs).to be_empty
    end
  end
end
