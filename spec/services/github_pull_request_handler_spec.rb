require "rails_helper"

RSpec.describe GithubPullRequestHandler do
  let(:repository) { "alphagov/whitehall" }
  let(:head_repository) { repository }
  let(:draft) { false }
  let(:action) { "opened" }
  let(:payload) do
    {
      "action" => action,
      "repository" => { "full_name" => repository },
      "pull_request" => {
        "number" => 6093,
        "draft" => draft,
        "head" => { "ref" => "my-feature", "repo" => { "full_name" => head_repository } },
      },
    }
  end

  def handle
    described_class.new(payload).handle!
  end

  def root_preview
    Preview.find_by(app_name: "whitehall", branch: "my-feature", parent_id: nil)
  end

  shared_examples "creates the preview" do
    it "creates a core stack preview of the PR's branch and queues its build" do
      expect(handle).to eq(:created)

      expect(root_preview).to have_attributes(full_stack: false, status: "queued", github_repo: "alphagov/whitehall", github_pr_number: 6093)
      expect(PreviewsCreateJob.jobs.size).to eq(1)
      expect(PreviewsCreateJob.jobs.last["args"].first).to eq(root_preview.id)
    end

    it "records an automatic event" do
      handle

      expect(Event.last).to have_attributes(action: "created", app_name: "whitehall", branch: "my-feature", automatic: true)
    end
  end

  shared_examples "does nothing" do
    it "doesn't touch any preview" do
      existing = create(:preview, app_name: "whitehall", branch: "my-feature", status: :running)

      expect(handle).to be_nil

      expect(Preview.count).to eq(1)
      expect(existing.reload).to be_running
      expect(Event.count).to eq(0)
      [PreviewsCreateJob, PreviewsRefreshJob, PreviewsDestroyJob].each { |job| expect(job.jobs).to be_empty }
    end
  end

  describe "a PR being opened" do
    include_examples "creates the preview"

    context "when it's a draft" do
      let(:draft) { true }

      it "waits for it to be ready for review" do
        expect(handle).to be_nil
        expect(Preview.count).to eq(0)
      end
    end

    context "when it already has a preview (e.g. a redelivery)" do
      it "doesn't create another, or queue another build" do
        create(:preview, app_name: "whitehall", branch: "my-feature")

        expect(handle).to be_nil

        expect(Preview.count).to eq(1)
        expect(PreviewsCreateJob.jobs).to be_empty
      end
    end

    context "when only a dependency preview of that app and branch exists" do
      it "still creates the PR's own preview" do
        parent = create(:preview, app_name: "frontend", branch: "other")
        create(:preview, app_name: "whitehall", branch: "my-feature", parent:)

        expect(handle).to eq(:created)
        expect(root_preview).to be_present
      end
    end
  end

  describe "a PR being reopened" do
    let(:action) { "reopened" }

    include_examples "creates the preview"
  end

  describe "a draft PR being marked ready for review" do
    let(:action) { "ready_for_review" }

    include_examples "creates the preview"
  end

  describe "a PR from a fork" do
    let(:head_repository) { "someone-else/whitehall" }

    include_examples "does nothing"

    it "doesn't create a preview, since it runs the code" do
      expect { handle }.not_to change(Preview, :count)
    end
  end

  describe "a PR whose fork has been deleted" do
    it "is ignored" do
      payload["pull_request"]["head"]["repo"] = nil

      expect(handle).to be_nil
      expect(Preview.count).to eq(0)
    end
  end

  describe "a PR on a repository that isn't enabled" do
    let(:repository) { "alphagov/frontend" }

    it "is ignored" do
      expect(handle).to be_nil
      expect(Preview.count).to eq(0)
    end
  end

  describe "a PR on a repository the manifest enables, which isn't whitehall's" do
    let(:repository) { "alphagov/frontend" }

    it "previews the app the manifest enables for that repository" do
      enabled = GovukApps.all.map { |app| app.name == "frontend" ? app.dup.tap { |copy| copy.create_preview_on_pr_open = true } : app }
      allow(GovukApps).to receive(:all).and_return(enabled)

      expect(handle).to eq(:created)

      expect(Preview.find_by(branch: "my-feature")).to have_attributes(app_name: "frontend")
    end
  end

  describe "a push to the PR's branch" do
    let(:action) { "synchronize" }

    it "refreshes its running preview" do
      preview = create(:preview, app_name: "whitehall", branch: "my-feature", status: :running)

      expect(handle).to eq(:refreshed)

      expect(PreviewsRefreshJob.jobs.size).to eq(1)
      expect(PreviewsRefreshJob.jobs.last["args"].first).to eq(preview.id)
    end

    it "refreshes even if the PR has since gone back to a draft" do
      payload["pull_request"]["draft"] = true
      create(:preview, app_name: "whitehall", branch: "my-feature", status: :running)

      expect(handle).to eq(:refreshed)
    end

    %w[queued waiting_for_image starting waking].each do |status|
      it "leaves a #{status} preview alone - its build resolves the latest image anyway" do
        create(:preview, app_name: "whitehall", branch: "my-feature", status:)

        expect(handle).to be_nil
        expect(PreviewsRefreshJob.jobs).to be_empty
        expect(PreviewsCreateJob.jobs).to be_empty
      end
    end

    it "retries a failed preview, since the push may well have fixed it" do
      preview = create(:preview, app_name: "whitehall", branch: "my-feature", status: :failed, status_message: "Oh no")

      expect(handle).to eq(:retried)

      expect(preview.reload).to have_attributes(status: "queued", status_message: nil)
      expect(PreviewsCreateJob.jobs.size).to eq(1)
      expect(PreviewsCreateJob.jobs.last["args"].first).to eq(preview.id)
    end

    it "doesn't try to refresh a preview that's going away" do
      create(:preview, app_name: "whitehall", branch: "my-feature", status: :stopping)

      expect(handle).to be_nil
      expect(PreviewsRefreshJob.jobs).to be_empty
    end

    context "when it has no preview yet (e.g. opened before webhooks were set up)" do
      include_examples "creates the preview"

      it "doesn't create one for a draft" do
        payload["pull_request"]["draft"] = true

        expect(handle).to be_nil
        expect(Preview.count).to eq(0)
      end
    end

    it "never refreshes a dependency preview of that app and branch" do
      parent = create(:preview, app_name: "frontend", branch: "other")
      create(:preview, app_name: "whitehall", branch: "my-feature", status: :running, parent:)

      handle

      expect(PreviewsRefreshJob.jobs).to be_empty
    end
  end

  describe "a PR being closed" do
    let(:action) { "closed" }

    it "tears down its preview" do
      preview = create(:preview, app_name: "whitehall", branch: "my-feature", status: :running)

      expect(handle).to eq(:destroyed)

      expect(preview.reload).to be_stopping
      expect(PreviewsDestroyJob.jobs.size).to eq(1)
      expect(PreviewsDestroyJob.jobs.last["args"].first).to eq(preview.id)
      expect(Event.last).to have_attributes(action: "deleted", preview_id: preview.id, automatic: true)
    end

    it "does the same whether it was merged or not, and even if it's a draft" do
      payload["pull_request"].merge!("merged" => true, "draft" => true)
      create(:preview, app_name: "whitehall", branch: "my-feature", status: :failed)

      expect(handle).to eq(:destroyed)
    end

    it "does nothing if there's no preview" do
      expect(handle).to be_nil
      expect(PreviewsDestroyJob.jobs).to be_empty
    end

    it "doesn't queue a second teardown for one already going away" do
      create(:preview, app_name: "whitehall", branch: "my-feature", status: :stopping)

      expect(handle).to be_nil
      expect(PreviewsDestroyJob.jobs).to be_empty
    end

    it "leaves dependency previews of that app and branch to their parent's teardown" do
      parent = create(:preview, app_name: "frontend", branch: "other")
      dependency = create(:preview, app_name: "whitehall", branch: "my-feature", status: :running, parent:)

      expect(handle).to be_nil

      expect(dependency.reload).to be_running
    end
  end

  %w[edited labeled converted_to_draft assigned review_requested].each do |ignored_action|
    describe "a #{ignored_action} PR" do
      let(:action) { ignored_action }

      include_examples "does nothing"
    end
  end
end
