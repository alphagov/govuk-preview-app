require "rails_helper"

RSpec.describe "POST /webhooks/github" do
  let(:secret) { "a-webhook-secret" }
  let(:body) { { zen: "Keep it logically awesome." }.to_json }

  before do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("PREVIEW_APP_GITHUB_WEBHOOK_SECRET", nil).and_return(secret)
  end

  def signature_for(payload, key = secret)
    "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', key, payload)}"
  end

  def deliver(event:, signature: signature_for(body), payload: body)
    headers = { "CONTENT_TYPE" => "application/json", "X-GitHub-Event" => event }
    headers["X-Hub-Signature-256"] = signature if signature
    post "/webhooks/github", params: payload, headers: headers
  end

  it "needs no Signon login, only a valid signature" do
    deliver(event: "ping")

    expect(response).to have_http_status(:ok)
  end

  it "rejects a delivery with no signature" do
    deliver(event: "ping", signature: nil)

    expect(response).to have_http_status(:forbidden)
  end

  it "rejects a delivery signed with the wrong secret" do
    deliver(event: "ping", signature: signature_for(body, "another-secret"))

    expect(response).to have_http_status(:forbidden)
  end

  it "rejects a delivery whose body doesn't match its signature" do
    deliver(event: "ping", signature: signature_for("something else"))

    expect(response).to have_http_status(:forbidden)
  end

  it "rejects everything when no webhook secret is configured" do
    allow(ENV).to receive(:fetch).with("PREVIEW_APP_GITHUB_WEBHOOK_SECRET", nil).and_return(nil)

    deliver(event: "ping", signature: signature_for(body, ""))

    expect(response).to have_http_status(:forbidden)
  end

  it "acknowledges, but ignores, events other than pull_request" do
    deliver(event: "push")

    expect(response).to have_http_status(:no_content)
  end

  describe "a pull_request event" do
    let(:body) do
      {
        action: "opened",
        repository: { full_name: "alphagov/whitehall" },
        pull_request: { number: 1, draft: false, head: { ref: "my-feature", repo: { full_name: "alphagov/whitehall" } } },
      }.to_json
    end

    it "is handled, and acknowledged with 202 if it did something" do
      deliver(event: "pull_request")

      expect(response).to have_http_status(:accepted)
      expect(Preview.find_by(app_name: "whitehall", branch: "my-feature")).to be_present
    end

    it "is acknowledged with 204 if there was nothing to do" do
      create(:preview, app_name: "whitehall", branch: "my-feature")

      deliver(event: "pull_request")

      expect(response).to have_http_status(:no_content)
    end

    it "is rejected as a bad request if the body isn't JSON" do
      deliver(event: "pull_request", payload: "not json", signature: signature_for("not json"))

      expect(response).to have_http_status(:bad_request)
    end
  end
end
