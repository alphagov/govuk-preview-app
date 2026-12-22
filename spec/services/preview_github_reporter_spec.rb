require "rails_helper"

RSpec.describe PreviewGithubReporter do
  let(:client) { instance_double(GithubDeployments, create_deployment: 4242, create_status: nil) }
  let(:attributes) { { app_name: "whitehall", branch: "my-feature", github_repo: "alphagov/whitehall", github_pr_number: 6093 } }
  let(:preview) { create(:preview, **attributes) }
  let(:reporter) { described_class.new(preview, client:) }

  before do
    allow(GithubDeployments).to receive(:configured?).and_return(true)
    allow(GovukError).to receive(:notify)
  end

  shared_examples "reports nothing" do
    it "doesn't talk to GitHub" do
      reporter.building!
      reporter.built!
      reporter.refreshing!
      reporter.refreshed!
      reporter.removed!

      expect(client).not_to have_received(:create_deployment)
      expect(client).not_to have_received(:create_status)
    end
  end

  context "when no deploy token is configured" do
    before { allow(GithubDeployments).to receive(:configured?).and_return(false) }

    include_examples "reports nothing"
  end

  context "when the preview wasn't created from a pull request" do
    let(:attributes) { { app_name: "whitehall", branch: "my-feature" } }

    include_examples "reports nothing"
  end

  context "when the preview has no repository on record" do
    let(:attributes) { { app_name: "whitehall", branch: "my-feature", github_pr_number: 6093 } }

    include_examples "reports nothing"
  end

  context "when the preview has no pull request number on record" do
    let(:attributes) { { app_name: "whitehall", branch: "my-feature", github_repo: "alphagov/whitehall" } }

    include_examples "reports nothing"
  end

  describe "#building!" do
    it "creates a deployment of the branch, named for the preview, and marks it in progress" do
      reporter.building!

      expect(client).to have_received(:create_deployment).with(
        repo: "alphagov/whitehall", ref: "my-feature", environment: preview.slug, description: "Preview of PR 6093",
      )
      expect(client).to have_received(:create_status).with(
        repo: "alphagov/whitehall", deployment_id: 4242, state: "in_progress", description: "Building the preview",
      )
      expect(preview.reload.github_deployment_id).to eq(4242)
    end

    it "carries on with the deployment it already has, if the build is being retried" do
      preview.update!(github_deployment_id: 99)

      reporter.building!

      expect(client).not_to have_received(:create_deployment)
      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 99, state: "in_progress"))
    end
  end

  describe "#built!" do
    before { preview.update!(github_deployment_id: 99) }

    it "links to the preview once it's running" do
      preview.update!(status: :running)

      reporter.built!

      expect(client).to have_received(:create_status).with(
        repo: "alphagov/whitehall", deployment_id: 99, state: "success", description: "The preview is ready", environment_url: preview.url,
      )
    end

    it "goes by the preview's current state, not what it was when the job loaded it" do
      Preview.find(preview.id).update!(status: :running)

      reporter.built!

      expect(client).to have_received(:create_status).with(hash_including(state: "success"))
    end

    it "reports why it failed" do
      preview.update!(status: :failed, status_message: "No image for my-feature")

      reporter.built!

      expect(client).to have_received(:create_status).with(
        repo: "alphagov/whitehall", deployment_id: 99, state: "failure", description: "No image for my-feature",
      )
    end

    it "keeps GitHub's 140 character limit on a description" do
      preview.update!(status: :failed, status_message: "x" * 255)

      reporter.built!

      expect(client).to have_received(:create_status).with(hash_including(description: "#{'x' * 137}..."))
    end

    it "says nothing about a preview that's neither running nor failed" do
      preview.update!(status: :starting)

      reporter.built!

      expect(client).not_to have_received(:create_status)
    end

    it "says nothing if there's no deployment to report to" do
      preview.update!(status: :running, github_deployment_id: nil)

      reporter.built!

      expect(client).not_to have_received(:create_status)
    end
  end

  describe "refreshing" do
    before { preview.update!(status: :running, github_deployment_id: 99) }

    it "starts a new deployment, for the new commit, as soon as it begins" do
      reporter.refreshing!

      expect(client).to have_received(:create_deployment).with(hash_including(ref: "my-feature", environment: preview.slug))
      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 4242, state: "in_progress", description: "Refreshing the preview"))
      expect(preview.reload.github_deployment_id).to eq(4242)
    end

    it "links to the new deployment, and retires the old one, once it's done" do
      reporter.refreshing!
      reporter.refreshed!

      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 4242, state: "success", environment_url: preview.url))
      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 99, state: "inactive"))
    end

    it "reports a refresh that couldn't happen, leaving the old deployment as it was" do
      reporter.refreshing!
      preview.update!(status_message: "Couldn't refresh: no image")

      reporter.refreshed!

      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 4242, state: "failure", description: "Couldn't refresh: no image"))
      expect(client).not_to have_received(:create_status).with(hash_including(deployment_id: 99, state: "inactive"))
    end

    it "goes by the preview's current state once it's done, too" do
      reporter.refreshing!
      Preview.find(preview.id).update!(status_message: "Couldn't refresh: no image")

      reporter.refreshed!

      expect(client).to have_received(:create_status).with(hash_including(deployment_id: 4242, state: "failure"))
    end

    it "has nothing more to say if the preview has gone to sleep meanwhile" do
      reporter.refreshing!
      preview.update!(status: :sleeping)

      reporter.refreshed!

      expect(client).not_to have_received(:create_status).with(hash_including(state: "success"))
      expect(client).not_to have_received(:create_status).with(hash_including(state: "failure"))
      expect(client).not_to have_received(:create_status).with(hash_including(state: "inactive"))
    end

    it "reports nothing when there was nothing to refresh, because the preview isn't running" do
      preview.update!(status: :sleeping)

      reporter.refreshing!
      reporter.refreshed!

      expect(client).not_to have_received(:create_deployment)
      expect(client).not_to have_received(:create_status)
    end

    it "reports nothing for a refresh that was never started" do
      reporter.refreshed!

      expect(client).not_to have_received(:create_status)
    end
  end

  describe "#removed!" do
    it "marks the preview's deployment inactive" do
      preview.update!(github_deployment_id: 99)

      reporter.removed!

      expect(client).to have_received(:create_status).with(
        repo: "alphagov/whitehall", deployment_id: 99, state: "inactive", description: "The preview has been removed",
      )
    end

    it "does nothing if it never had a deployment" do
      reporter.removed!

      expect(client).not_to have_received(:create_status)
    end
  end

  describe "when GitHub fails" do
    before do
      allow(client).to receive(:create_deployment).and_raise(GithubDeployments::Error, "GitHub API error (403)")
      allow(client).to receive(:create_status).and_raise(GithubDeployments::Error, "GitHub API error (500)")
    end

    it "never breaks the build - it's reported, not raised" do
      preview.update!(github_deployment_id: 99, status: :running)

      expect {
        reporter.building!
        reporter.built!
        reporter.refreshing!
        reporter.refreshed!
        reporter.removed!
      }.not_to raise_error

      expect(GovukError).to have_received(:notify).with(an_instance_of(GithubDeployments::Error)).at_least(:once)
    end

    it "doesn't record a deployment it failed to create" do
      reporter.building!

      expect(preview.reload.github_deployment_id).to be_nil
    end
  end

  it "copes with the preview having been deleted meanwhile" do
    preview.update!(status: :running, github_deployment_id: 99)
    reporter.refreshing!
    preview.destroy!

    expect { reporter.refreshed! }.not_to raise_error
  end
end
