require "rails_helper"

RSpec.describe GithubDeployments do
  let(:token) { "a-deploy-token" }
  let(:client) { described_class.new }

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("PREVIEW_APP_GITHUB_DEPLOY_TOKEN", nil).and_return(token)
  end

  def json_response(status, body = {})
    { status:, body: body.to_json, headers: { "Content-Type" => "application/json" } }
  end

  describe ".configured?" do
    it "is true with a token" do
      expect(described_class).to be_configured
    end

    it "is false without one" do
      allow(ENV).to receive(:fetch).with("PREVIEW_APP_GITHUB_DEPLOY_TOKEN", nil).and_return(nil)

      expect(described_class).not_to be_configured
    end

    it "is false with a blank one" do
      allow(ENV).to receive(:fetch).with("PREVIEW_APP_GITHUB_DEPLOY_TOKEN", nil).and_return("")

      expect(described_class).not_to be_configured
    end
  end

  describe "#create_deployment" do
    let(:request) do
      stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments")
        .with(
          headers: { "Authorization" => "Bearer a-deploy-token", "Accept" => "application/vnd.github+json" },
          body: {
            ref: "my-feature",
            environment: "whitehall-my-feature",
            description: "Preview of PR 6093",
            auto_merge: false,
            required_contexts: [],
            transient_environment: true,
            production_environment: false,
          }.to_json,
        )
        .to_return(json_response(201, id: 4242))
    end

    it "creates a transient deployment of the branch, and returns its id" do
      request

      id = client.create_deployment(repo: "alphagov/whitehall", ref: "my-feature", environment: "whitehall-my-feature", description: "Preview of PR 6093")

      expect(id).to eq(4242)
      expect(request).to have_been_requested
    end

    it "raises if GitHub refuses" do
      stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments")
        .to_return(json_response(403, message: "Resource not accessible by personal access token"))

      expect { client.create_deployment(repo: "alphagov/whitehall", ref: "x", environment: "y", description: "z") }
        .to raise_error(GithubDeployments::Error, /403.*Resource not accessible/)
    end

    it "raises, rather than hanging, if GitHub can't be reached" do
      stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments").to_timeout

      expect { client.create_deployment(repo: "alphagov/whitehall", ref: "x", environment: "y", description: "z") }
        .to raise_error(GithubDeployments::Error, /GitHub/)
    end
  end

  describe "#create_status" do
    it "posts a state, linking to the preview" do
      request = stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments/4242/statuses")
        .with(
          headers: { "Authorization" => "Bearer a-deploy-token", "Accept" => "application/vnd.github+json" },
          body: { state: "success", description: "Ready", environment_url: "https://whitehall-my-feature.example.com" }.to_json,
        )
        .to_return(json_response(201))

      client.create_status(repo: "alphagov/whitehall", deployment_id: 4242, state: "success", description: "Ready", environment_url: "https://whitehall-my-feature.example.com")

      expect(request).to have_been_requested
    end

    it "leaves out an environment_url if there isn't one" do
      request = stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments/4242/statuses")
        .with(body: { state: "in_progress", description: "Starting" }.to_json)
        .to_return(json_response(201))

      client.create_status(repo: "alphagov/whitehall", deployment_id: 4242, state: "in_progress", description: "Starting")

      expect(request).to have_been_requested
    end

    it "raises if GitHub refuses" do
      stub_request(:post, "https://api.github.com/repos/alphagov/whitehall/deployments/4242/statuses")
        .to_return(json_response(404, message: "Not Found"))

      expect { client.create_status(repo: "alphagov/whitehall", deployment_id: 4242, state: "success", description: "Ready") }
        .to raise_error(GithubDeployments::Error, /404/)
    end
  end
end
