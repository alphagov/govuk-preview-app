# Where GitHub delivers webhook events. Deliberately not an
# ApplicationController: GitHub has no Signon login, so the only proof a
# delivery is genuine is the HMAC of its body, signed with the secret
# shared when the webhook was set up.
class GithubWebhooksController < ActionController::API
  before_action :verify_signature!

  def create
    head(request.headers["X-GitHub-Event"] == "ping" ? :ok : :no_content)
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
