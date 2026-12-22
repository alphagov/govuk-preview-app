# Writes to GitHub's Deployments API, so a pull request shows its preview as
# a deployment - and links to it - like Heroku's review apps do.
#
# Needs PREVIEW_APP_GITHUB_DEPLOY_TOKEN: a token that can write deployments
# to the repositories it's used for.
class GithubDeployments
  class Error < StandardError; end

  GITHUB_API = "https://api.github.com".freeze
  TIMEOUT_SECONDS = 10
  NETWORK_ERRORS = [Net::OpenTimeout, Net::ReadTimeout, SocketError, SystemCallError, OpenSSL::SSL::SSLError].freeze

  def self.configured?
    ENV.fetch("PREVIEW_APP_GITHUB_DEPLOY_TOKEN", nil).present?
  end

  def initialize
    @token = ENV.fetch("PREVIEW_APP_GITHUB_DEPLOY_TOKEN", nil)
  end

  # Returns the new deployment's id. Transient, as a preview is only
  # temporary, and with no required status checks to wait for.
  def create_deployment(repo:, ref:, environment:, description:)
    post("/repos/#{repo}/deployments", {
      ref:,
      environment:,
      description:,
      auto_merge: false,
      required_contexts: [],
      transient_environment: true,
      production_environment: false,
    }).fetch("id")
  end

  # state is one of GitHub's: in_progress, success, failure or inactive.
  def create_status(repo:, deployment_id:, state:, description: nil, environment_url: nil)
    post("/repos/#{repo}/deployments/#{deployment_id}/statuses", { state:, description:, environment_url: }.compact)
  end

private

  attr_reader :token

  def post(path, body)
    uri = URI("#{GITHUB_API}#{path}")
    request = Net::HTTP::Post.new(uri)
    request["Accept"] = "application/vnd.github+json"
    request["Authorization"] = "Bearer #{token}"
    request["Content-Type"] = "application/json"
    request.body = body.to_json

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: TIMEOUT_SECONDS, read_timeout: TIMEOUT_SECONDS) do |http|
      http.request(request)
    end
    raise Error, "GitHub API error (#{response.code}) for POST #{path}: #{response.body.to_s.truncate(300)}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  rescue *NETWORK_ERRORS => e
    raise Error, "Couldn't reach GitHub for POST #{path}: #{e.class}"
  end
end
