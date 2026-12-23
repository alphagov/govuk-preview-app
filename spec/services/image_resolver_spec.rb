require "rails_helper"

RSpec.describe ImageResolver do
  let(:app) { GovukApps.find("whitehall") }
  let(:manifest_url) { %r{\Ahttps://ghcr\.io/v2/alphagov/govuk/whitehall/manifests/} }
  let(:head_sha) { "ddb8ad658f610fa0ccf7c92630a577ca0d004fe9" }

  def resolver_for(branch)
    described_class.new(app, branch).tap { |resolver| allow(resolver).to receive(:pause) }
  end

  before do
    stub_request(:get, "https://ghcr.io/token?scope=repository:alphagov/govuk/whitehall:pull")
      .to_return(json_response({ token: "anon" }))
  end

  it "derives the image name from the manifest's repo_url" do
    expect(resolver_for("main").image_name).to eq("whitehall")
  end

  it "resolves main to the latest release tag's image" do
    stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/releases/latest")
      .to_return(json_response({ tag_name: "v3355" }))
    stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/v3355").to_return(status: 200)

    expect(resolver_for("main").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:v3355")
  end

  describe "reading GitHub's API" do
    let(:releases_url) { "https://api.github.com/repos/alphagov/whitehall/releases/latest" }

    before do
      stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/v3355").to_return(status: 200)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PREVIEW_APP_READ_ONLY_GITHUB_TOKEN").and_return(token)
    end

    context "with a read-only token" do
      let(:token) { "a-read-only-token" }

      it "authenticates with it, to lift GitHub's rate limit" do
        request = stub_request(:get, releases_url)
          .with(headers: { "Authorization" => "Bearer a-read-only-token" })
          .to_return(json_response({ tag_name: "v3355" }))

        resolver_for("main").resolve!

        expect(request).to have_been_requested
      end
    end

    [nil, ""].each do |unset|
      context "with the token #{unset.inspect}" do
        let(:token) { unset }

        it "reads anonymously" do
          request = stub_request(:get, releases_url)
            .with { |request| !request.headers.key?("Authorization") }
            .to_return(json_response({ tag_name: "v3355" }))

          resolver_for("main").resolve!

          expect(request).to have_been_requested
        end
      end
    end
  end

  def stub_branch_head(branch_path, sha)
    stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/git/ref/heads/#{branch_path}")
      .to_return(json_response({ object: { type: "commit", sha: } }))
  end

  it "resolves a branch to its head commit's image, waiting until it's been pushed" do
    stub_branch_head("my-branch", head_sha)
    manifest = stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/#{head_sha}")
      .to_return({ status: 404 }, { status: 200 })

    expect(resolver_for("my-branch").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")
    expect(manifest).to have_been_requested.twice
  end

  # "Build image from PR" cancels a pull request's previous run when it's
  # pushed to again (its `concurrency` has `cancel-in-progress`), so the
  # commit a preview first waited for may never be built at all.
  describe "waiting for a branch that's pushed to again" do
    let(:new_head_sha) { "5c3e1b9a07d4f26e8b0a91d3c7f54e2a6b8d0f13" }

    # `pause` is stubbed out, so without this an image that never appears
    # would be polled for the full half hour.
    before do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("PREVIEW_APP_IMAGE_WAIT_SECONDS", 1800).and_return("2")
    end

    def stub_head_moving(*shas)
      stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/git/ref/heads/my-branch")
        .to_return(*shas.map { |sha| json_response({ object: { type: "commit", sha: } }) })
    end

    def stub_manifest(tag, *statuses)
      stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/#{tag}")
        .to_return(*statuses.map { |status| { status: } })
    end

    it "follows it to its newest commit, rather than waiting for one that was never built" do
      head = stub_head_moving(head_sha, new_head_sha)
      stub_manifest(head_sha, 404)
      stub_manifest(new_head_sha, 404, 200)

      expect(resolver_for("my-branch").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:#{new_head_sha}")
      # Once to start with, then again after each of the two polls that found nothing.
      expect(head).to have_been_requested.times(3)
    end

    it "asks GitHub where the branch is again after every poll, and keeps waiting for the same commit if it hasn't moved" do
      head = stub_head_moving(head_sha)
      stub_manifest(head_sha, 404, 404, 404, 200)

      expect(resolver_for("my-branch").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")
      # Once to start with, then again after each of the three polls that found nothing.
      expect(head).to have_been_requested.times(4)
    end

    it "doesn't go looking for a newer release when waiting for main's" do
      releases = stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/releases/latest")
        .to_return(json_response({ tag_name: "v3355" }))
      stub_manifest("v3355", 404, 404, 404, 200)

      expect(resolver_for("main").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:v3355")
      expect(releases).to have_been_requested.once
    end
  end

  # "Build image from PR" can't tag the image with a branch name like this
  # - but always tags it with the commit.
  it "resolves a branch with slashes in its name" do
    stub_branch_head("dependabot/bundler/rails-8.1", head_sha)
    stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/#{head_sha}").to_return(status: 200)

    expect(resolver_for("dependabot/bundler/rails-8.1").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")
  end

  it "keeps a branch name from changing which GitHub API path is asked for" do
    stub_branch_head("a%23b%3Fc", head_sha)
    stub_request(:head, "https://ghcr.io/v2/alphagov/govuk/whitehall/manifests/#{head_sha}").to_return(status: 200)

    expect(resolver_for("a#b?c").resolve!).to eq("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")
  end

  it "raises a helpful error for a branch that isn't on GitHub" do
    stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/git/ref/heads/no-such-branch").to_return(status: 404)

    expect { resolver_for("no-such-branch").resolve! }
      .to raise_error(described_class::ImageError, %(Couldn't find "no-such-branch" in alphagov/whitehall on GitHub))
  end

  it "points the image at PREVIEW_APP_IMAGE_REGISTRY when set (e.g. the ECR pull-through cache)" do
    stub_request(:get, "https://api.github.com/repos/alphagov/whitehall/releases/latest").to_return(json_response({ tag_name: "v1" }))
    stub_request(:head, manifest_url).to_return(status: 200)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("PREVIEW_APP_IMAGE_REGISTRY", anything).and_return("123.dkr.ecr.eu-west-1.amazonaws.com/github/alphagov/govuk")

    expect(resolver_for("main").resolve!).to eq("123.dkr.ecr.eu-west-1.amazonaws.com/github/alphagov/govuk/whitehall:v1")
  end

  it "raises a helpful error when the image never appears" do
    stub_branch_head("my-branch", head_sha)
    stub_request(:head, manifest_url).to_return(status: 404)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("PREVIEW_APP_IMAGE_WAIT_SECONDS", 1800).and_return("-1")

    expect { resolver_for("my-branch").resolve! }
      .to raise_error(described_class::ImageError, /whitehall:#{head_sha} \(my-branch's latest commit\) was published.*Build image from PR/)
  end

  describe "#latest_image?" do
    let(:newer_sha) { "5c3e1b9a07d4f26e8b0a91d3c7f54e2a6b8d0f13" }

    it "is true for the image of the branch's latest commit, from whichever registry" do
      stub_branch_head("my-branch", head_sha)

      expect(resolver_for("my-branch").latest_image?("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")).to be(true)
      expect(resolver_for("my-branch").latest_image?("123.dkr.ecr.eu-west-1.amazonaws.com/github/alphagov/govuk/whitehall:#{head_sha}")).to be(true)
    end

    it "is false once the branch has been pushed to since" do
      stub_branch_head("my-branch", newer_sha)

      expect(resolver_for("my-branch").latest_image?("ghcr.io/alphagov/govuk/whitehall:#{head_sha}")).to be(false)
    end

    it "isn't fooled by a tag that merely ends with the commit" do
      stub_branch_head("my-branch", head_sha)

      expect(resolver_for("my-branch").latest_image?("ghcr.io/alphagov/govuk/whitehall:v1-#{head_sha}")).to be(false)
    end
  end

  describe "local: sources" do
    it "resolves to the locally-loaded image, without asking GitHub or GHCR" do
      enable_local_images

      expect(resolver_for("local:my-branch-abc1234").resolve!).to eq("govuk-preview-local/whitehall:my-branch-abc1234")
      expect(WebMock).not_to have_requested(:any, /github|ghcr/)
    end

    it "uses the repo's image for a manifest entry sharing it (draft-frontend -> frontend)" do
      enable_local_images

      expect(described_class.new(GovukApps.find("draft-frontend"), "local:x").resolve!).to eq("govuk-preview-local/frontend:x")
    end

    it "refuses local images unless enabled" do
      expect { resolver_for("local:my-branch").resolve! }.to raise_error(described_class::ImageError, /only available in local development/)
    end

    it "refuses a tag that could smuggle in another image" do
      enable_local_images

      expect { resolver_for("local:ghcr.io/evil/image").resolve! }.to raise_error(described_class::ImageError, /isn't a valid image tag/)
    end
  end
end
