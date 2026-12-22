# Where GitHub delivers webhook events. Deliberately not an
# ApplicationController: GitHub has no Signon login, so the only proof a
# delivery is genuine is the HMAC of its body, signed with the secret
# shared when the webhook was set up.
class GithubWebhooksController < ActionController::API
  before_action :verify_signature!

  def create
    case request.headers["X-GitHub-Event"]
    when "ping"
      head :ok
    when "pull_request"
      # 202 if it did something, 204 if there was nothing to do.
      head(GithubPullRequestHandler.new(JSON.parse(request.raw_post)).handle! ? :accepted : :no_content)
    else
      head :no_content
    end
  rescue JSON::ParserError
    head :bad_request
  end

private

  def verify_signature!
    secret = ENV.fetch("PREVIEW_APP_GITHUB_WEBHOOK_SECRET", nil)
    # Never accept a delivery signed with an empty key, i.e. when unconfigured.
    # 403, not 401: Warden (from gds-sso) turns any 401 into a redirect to
    # Signon's login page, which GitHub can't follow.
    return head(:forbidden) if secret.blank?

    expected = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, request.raw_post)}"
    given = request.headers["X-Hub-Signature-256"].to_s
    head(:forbidden) unless ActiveSupport::SecurityUtils.secure_compare(given, expected)
  end
end
