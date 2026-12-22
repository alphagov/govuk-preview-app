require "json"
require "net/http"

# Finds the prebuilt image for an app at a given branch - the Kubernetes
# runtime's replacement for Checkout + `docker build` (see PreviewRuntime).
# Nothing is built in-cluster: building needs either a privileged Docker
# daemon or a builder that breaks the `restricted` Pod Security standard,
# and the result would have to be pushed to a registry anyway, since
# Kubernetes nodes only ever run images they can pull.
#
# Instead it relies on images GOV.UK's own GitHub Actions already push to
# GHCR:
# - `main` - every release is built and pushed by the app's own deploy.yml,
#   tagged with its release tag (e.g. v1234). We use the latest release, so
#   a dependency always runs whatever's currently on integration.
# - any other branch - the app's "Build image from PR" workflow, with
#   pushing enabled, tags every PR commit's image with its full commit SHA
#   (see Whitehall's, and govuk-infrastructure's build-push-arm-image.yml
#   it calls). We look up the branch's head commit on GitHub and wait for
#   that commit's image to appear, since a just-pushed branch's build may
#   still be running. Not the branch-name tag the workflow also pushes:
#   that's skipped for a branch with a `/` in its name, and straight after
#   a push it still points at the previous commit's image for the few
#   minutes the build takes. A commit's tag is also new with every push,
#   so a node always pulls it, never reusing an older image it already
#   has under the same name.
# - `local:<tag>` - locally only (PREVIEW_APP_LOCAL_IMAGES=true), an image
#   built from a developer's own working tree by bin/preview-build and
#   loaded straight into the kind cluster's node - so code that was never
#   pushed anywhere can be previewed. Nothing is looked up or pulled.
class ImageResolver
  class ImageError < StandardError; end

  LOCAL_PREFIX = "local:".freeze
  # Must match bin/preview-build.
  LOCAL_REPOSITORY = "govuk-preview-local".freeze
  # A Docker tag: we only ever let a user choose the tag, never the image
  # name or registry, so a `local:` source can't point at an arbitrary
  # image.
  LOCAL_TAG_FORMAT = /\A[a-z0-9][a-z0-9._-]{0,127}\z/

  GITHUB_API = "https://api.github.com".freeze
  GHCR = "ghcr.io".freeze
  GHCR_NAMESPACE = "alphagov/govuk".freeze
  POLL_INTERVAL = 30

  attr_reader :app, :branch

  def self.local?(branch)
    branch.to_s.start_with?(LOCAL_PREFIX)
  end

  def self.local_tag(branch)
    branch.delete_prefix(LOCAL_PREFIX)
  end

  def self.local_images_enabled?
    ENV["PREVIEW_APP_LOCAL_IMAGES"] == "true"
  end

  def self.local_image?(image)
    image.to_s.start_with?("#{LOCAL_REPOSITORY}/")
  end

  def initialize(app, branch)
    @app = app
    @branch = branch
  end

  # Returns a full image reference to run, e.g.
  # "<registry>/whitehall:3f2c...". The registry defaults to GHCR itself,
  # but on integration it points at the ECR pull-through cache in front of
  # it - the same one every real GOV.UK app's image is pulled through.
  def resolve!
    return local_image if self.class.local?(branch)

    tag = wait_until_published!(branch == "main" ? latest_release_tag : head_commit_sha)
    "#{registry}/#{image_name}:#{tag}"
  end

  def image_name
    File.basename(URI.parse(app.repo_url).path, ".git")
  end

  def latest_image?(image)
    image.to_s.end_with?(":#{head_commit_sha}")
  end

private

  # Images are per repo, not per manifest entry - so one local build of
  # frontend serves both frontend and draft-frontend.
  def local_image
    raise ImageError, "Local images are only available in local development" unless self.class.local_images_enabled?

    tag = self.class.local_tag(branch)
    raise ImageError, "#{tag.inspect} isn't a valid image tag" unless tag.match?(LOCAL_TAG_FORMAT)

    "#{LOCAL_REPOSITORY}/#{image_name}:#{tag}"
  end

  def registry
    ENV.fetch("PREVIEW_APP_IMAGE_REGISTRY", "#{GHCR}/#{GHCR_NAMESPACE}")
  end

  def repo_path
    URI.parse(app.repo_url).path.delete_prefix("/").delete_suffix(".git")
  end

  def latest_release_tag
    github_get("/repos/#{repo_path}/releases/latest").fetch("tag_name")
  end

  # Each part of the branch name is escaped, so it can't change which API
  # path is asked for.
  def head_commit_sha
    ref = branch.split("/").map { |part| ERB::Util.url_encode(part) }.join("/")
    github_get("/repos/#{repo_path}/git/ref/heads/#{ref}").dig("object", "sha")
  end

  def github_get(path)
    uri = URI("#{GITHUB_API}#{path}")
    req = Net::HTTP::Get.new(uri)
    req["Accept"] = "application/vnd.github+json"
    # Optional - only to lift the unauthenticated rate limit (60 requests
    # an hour); every repo we read is public.
    token = ENV["PREVIEW_APP_READ_ONLY_GITHUB_TOKEN"]
    req["Authorization"] = "Bearer #{token}" if token.present?

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(req) }
    raise ImageError, "Couldn't find #{branch.inspect} in #{repo_path} on GitHub" if response.code == "404"
    raise ImageError, "GitHub API error (#{response.code}) for #{path}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  end

  # Waits until the image with the given tag has been published, and returns
  # the tag of the image that was published.
  #
  # For a branch, that isn't always the tag we were given. The branch can be
  # pushed to while we're waiting, and when it is, the "Build image from PR"
  # workflow cancels its build of the previous commit, so the image we were
  # waiting for never gets published. To cope with that, each time we poll
  # and find the image isn't there yet, we ask GitHub for the branch's latest
  # commit again, and wait for that commit's image instead.
  #
  # (main isn't affected: it waits for the latest release, which doesn't get
  # replaced in this way.)
  def wait_until_published!(tag)
    deadline = Time.current + wait_timeout

    until published?(tag)
      if Time.current > deadline
        commit = branch == "main" ? "" : " (#{branch}'s latest commit)"
        raise ImageError,
              "No image #{GHCR}/#{GHCR_NAMESPACE}/#{image_name}:#{tag}#{commit} was published within #{wait_timeout / 60} " \
              "minutes - check the \"Build image from PR\" workflow ran on this branch in #{repo_path}"
      end

      pause
      tag = head_commit_sha unless branch == "main"
    end

    tag
  end

  # Always checked against GHCR itself, even when pods pull through ECR:
  # a pull-through cache only knows about an image once something has
  # already pulled it.
  def published?(tag)
    uri = URI("https://#{GHCR}/v2/#{GHCR_NAMESPACE}/#{image_name}/manifests/#{tag}")
    req = Net::HTTP::Head.new(uri)
    req["Authorization"] = "Bearer #{ghcr_token}"
    req["Accept"] = [
      "application/vnd.oci.image.index.v1+json",
      "application/vnd.oci.image.manifest.v1+json",
      "application/vnd.docker.distribution.manifest.list.v2+json",
      "application/vnd.docker.distribution.manifest.v2+json",
    ].join(", ")

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(req) }
    response.is_a?(Net::HTTPSuccess)
  end

  # GHCR wants a bearer token even for anonymous pulls of public images.
  def ghcr_token
    uri = URI("https://#{GHCR}/token?scope=repository:#{GHCR_NAMESPACE}/#{image_name}:pull")
    JSON.parse(Net::HTTP.get(uri)).fetch("token")
  end

  def wait_timeout
    ENV.fetch("PREVIEW_APP_IMAGE_WAIT_SECONDS", 1800).to_i
  end

  def pause
    sleep POLL_INTERVAL
  end
end
