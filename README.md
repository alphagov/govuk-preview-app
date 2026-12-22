# GOV.UK Preview App

A lightweight orchestrator for running disposable, branch-specific preview instances of GOV.UK applications on Kubernetes. Given an app and a branch, it runs the image that branch's own CI already built, alongside a dedicated copy of every service it depends on - so, for example, several branches of Whitehall (each with its own Publishing API, Content Stores, Frontends and databases) can be previewed side by side, each at its own hostname.

It runs the same way locally (in a [kind](https://kind.sigs.k8s.io/) cluster) as on integration, and doesn't depend on [govuk-docker](https://github.com/alphagov/govuk-docker) - the two can run side by side.

## How it works

Preview App is a Rails app plus a Sidekiq worker. It never builds or runs anything itself: it asks the Kubernetes API to create ordinary, unprivileged objects in a dedicated `previews` namespace, using a service account that can only manage that one namespace (see `kubernetes/previews/role.yaml`).

### Where images come from

Nothing is built in the cluster. `ImageResolver` finds the image GOV.UK's own GitHub Actions already pushed to `ghcr.io/alphagov/govuk/<repo>`:

- **`main`** - the app's latest release, tagged e.g. `v1234` by its own deploy workflow. Every dependency preview runs `main` unless another branch is chosen for it, so these work out of the box.
- **any other branch** - the image tagged with the branch's head commit SHA, pushed by the app's "Build image from PR" workflow (with pushing enabled). A preview waits (`waiting_for_image`) until it appears, so you can create one straight after pushing. If the branch is pushed to again while it waits, it waits for the new head commit's image instead: the workflow cancels the build of the commit before, so that image may never appear. The head commit is looked up on GitHub, so this works for any branch with an open pull request, even one with a `/` in its name (which the workflow can't also tag the image with).
- **`local:<tag>`** - local development only: an image built from your own checkout by `bin/preview-build` and loaded straight into the kind cluster. See [Previewing local code](#previewing-local-code).

On integration, images are pulled through GOV.UK's ECR pull-through cache in front of GHCR (`PREVIEW_APP_IMAGE_REGISTRY`).

### The manifest

`config/govuk_apps.yml` (parsed by `lib/govuk_apps.rb`) lists every app Preview App can preview: its `repo_url` (which must be under `alphagov/`), an optional `database`, optional `dependencies` (other manifest entries that must be running first - some only in a full stack, see [Core and full stacks](#core-and-full-stacks)), optional `setup_tasks` and `worker_command`, `publicly_readable` for a dependency that's safe to make hostname-routable (see Routing), `create_preview_on_pr_open` for an app whose pull requests get a preview (see [Pull requests](#pull-requests)), and a fixed `env` hash for anything that app needs pointed at a real GOV.UK service.

### Building a preview

Creating a `Preview` (an app name + branch) enqueues `PreviewsCreateJob`, which delegates to `PreviewBuilder#build!`. This drives the preview through `queued` → `waiting_for_image` → `starting` → `running`, or `failed` at any step:

1. **Dependencies first.** For each app named in the manifest's `dependencies`, in order, build a fresh, dedicated `Preview` (on the branch the top-level preview recorded for that app in `dependency_branches` - `main`, unless the new-preview form chose another - and never shared across parents) recursively, and inject its `PLEK_SERVICE_<NAME>_URI` (`http://<its Service name>`) into the parent's env once it's running. Order matters: each dependency also inherits the resolved `PLEK_SERVICE_*_URI`s of every dependency built *before* it in the same list - e.g. Whitehall's `frontend` dependency, declared after `publishing-api`, ends up pointed at the preview's own Content Store, not Frontend's default of the real GOV.UK one.
2. **Resolve the image** (`ImageResolver`) - see above.
3. **Config overrides** (`ConfigOverrides`) - a fixed initializer, mounted into every pod from a ConfigMap, fixing problems a plain env var can't reach: some apps hardcode an `x_sendfile_header`, some apps' `database.yml` ignores `DATABASE_URL` in production, and some set `config.hosts` to a real GOV.UK-only allowlist that would 403 every preview hostname.
4. **Database**, if the manifest declares one (`KubernetesDatabaseRunner`) - a dedicated, never-shared MySQL, Postgres (or PostGIS) or MongoDB StatefulSet with its own small volume, then a `db:create db:schema:load` Job (or, for Mongoid apps, `db:mongoid:create_indexes`) and a `db:seed` Job.
5. **Setup tasks**, if the manifest declares any - each named `bin/rails` task, in order, as its own Job (e.g. the taxonomy Whitehall needs in Publishing API before a document can be tagged).
6. **Start** (`KubernetesRunner#start!`) - a Deployment and a Service, waiting until the app is actually serving. If the manifest declares a `worker_command`, a second Deployment runs that from the same image (e.g. Publishing API's Sidekiq worker, which pushes published content to Content Store).

Every object is named by `ContainerName` (the preview's slug, truncated and hashed to fit Kubernetes' 63-character name limit) and labelled with the preview's id.

Every preview pod runs as its image's own non-root user, with no Kubernetes API token, under the `restricted` Pod Security standard - the `previews` namespace rejects anything else.

### Core and full stacks

By default a preview runs its *core* stack: the app and only the dependencies it needs to work - e.g. Whitehall and Publishing API (with its worker and database). Publishing API is never left out: what a Whitehall preview is usually for is Whitehall's own interaction with it - e.g. how Whitehall handles Publishing API's validation errors - so it has to be the real thing. Content Store is downstream of Publishing API, so largely irrelevant to Whitehall itself. For apps that have one, checking the "Full stack" option when starting up the app also runs the app's `full_stack_mode_only` dependencies - for Whitehall, both Frontends and Asset Manager, and both Content Stores (via Publishing API) - so published and draft pages can actually be viewed, for roughly twice the memory.

A dependency only runs its own `full_stack_mode_only` dependencies too if it's declared with `include_its_full_stack_dependencies_when_running_in_full_stack_mode` - as Whitehall's Publishing API is, for its Content Stores, but its Frontend isn't. E.g. Frontend's full stack runs Locations API, Local Links Manager and Places Manager for its postcode pages (local transactions, licences, find your council, find nearest places), but Whitehall's full stack - which runs Frontend just to view published pages - doesn't. To try those, preview Frontend's full stack. They have only a little data: Locations API knows only its seeded postcodes (e.g. E1 8QS and WV14 8TU), Local Links Manager has local authorities but no links to their services, and Places Manager has whatever datasets are uploaded through its admin.

In a core stack (or for a dependency that doesn't include its own `full_stack_mode_only` dependencies), an app that would have used a left-out dependency is pointed at a shared stand-in instead (`kubernetes/previews/sink.yaml`), which accepts and discards everything - e.g. Publishing API, which has no setting to stop it pushing content to its Content Stores. That address is only given to the app that needs it, so e.g. Whitehall still reads the real GOV.UK Content Store, as before.

An app whose full stack includes its own Frontends can link to them too: e.g. Whitehall's "View on website" and "Preview on website" links (and every other public link it builds) point at its preview's Frontend and draft Frontend in a full stack, via `env_aliases` setting `GOVUK_WEBSITE_ROOT` and `PLEK_SERVICE_DRAFT_ORIGIN_URI`, and at the real integration site otherwise. Every preview runs with `GOVUK_ENVIRONMENT=integration`, which is how apps should tell which environment they're in.

Whitehall's full stack runs its own Asset Manager, so uploads (e.g. a news story's lead image) can be seen on its Frontends: Whitehall builds asset URLs from it (`GOVUK_ASSET_ROOT`, via `env_aliases`). It stores files on a volume rather than S3, skips virus scanning, and serves every asset at its public hostname whether it's draft or not - only the pages that link to an asset decide whether it's seen. That hostname serves only assets (`public_paths`); its API stays internal to the cluster. Whitehall and Asset Manager each run their worker as a second container in their web pod, sharing a directory with it (`shared_volumes`).

A running preview can be switched between the two from the previews page (`PreviewResizer`). Nothing already running is rebuilt or loses data: the extra apps are added (or removed), and anything whose dependency addresses change is restarted with the new ones (`PreviewBuilder#reconfigure!`). On adding the full stack, Publishing API then re-sends everything it holds to the new Content Stores (`resync_tasks` in the manifest).

### Refreshing

After pushing to a branch, a running preview can be refreshed from the previews page to pick up the branch's latest image, without deleting and rebuilding its stack (`PreviewRefresher`). Its image is resolved again - waiting, if need be, for the commit just pushed to finish building, rather than picking up the previous commit's image. Then its database is migrated with the new image (`db:migrate`, or `db:mongoid:create_indexes` for a Mongoid app) and only its own Deployments are restarted on it (`PreviewBuilder#reconfigure!`). Its dependencies, databases and everything published into them are kept. A `main` preview moves onto the app's latest release.

Until the new version is up, the preview keeps serving the old one, saying it's refreshing; if the new image never appears, it carries on running the old one. A `local:` preview can't be refreshed - its image never changes - so build and create a new one instead.

### Pull requests

A GitHub webhook (`POST /webhooks/github`, `GithubWebhooksController`) keeps a preview in step with a pull request, with no one needing to use the previews page (`GithubPullRequestHandler`). It's enabled per app, by `create_preview_on_pr_open` in the manifest. It only acts on pull requests from a branch of the app's own repository - never a fork's, since a preview runs the branch's code - and previews the core stack.

- **Opened, reopened, or marked ready for review** - creates a preview of the PR's branch. A draft waits until it's ready for review.
- **Pushed to** - refreshes a running preview, as above. A failed preview is retried, as a push may well have fixed it. One that isn't running yet - or is asleep - is left alone, and catches up with the branch once it is. While it's waiting for its image it follows the branch to its newest commit itself (see [Where images come from](#where-images-come-from)). One that was already starting up, or asleep, is refreshed as soon as it's running, if the branch has moved on in the meantime.
- **Closed (merged or not)** - tears the preview down.

These show as automatic events. Deliveries are verified against `PREVIEW_APP_GITHUB_WEBHOOK_SECRET` (the HMAC in `X-Hub-Signature-256`), and anything is refused while it's unset.

The PR also shows the preview as a deployment, like Heroku's review apps do: "in progress" while it builds or refreshes, then linking to the preview once it's ready (or saying why it couldn't be), and "inactive" once it's removed (`PreviewGithubReporter`, called by the jobs that build, refresh and destroy previews). This needs `PREVIEW_APP_GITHUB_DEPLOY_TOKEN` - a token that can write deployments to the repository. It's a different token from the optional `PREVIEW_APP_READ_ONLY_GITHUB_TOKEN`, which only lifts the rate limit on reading public repositories. Without it, previews are still managed, just not reported. A GitHub failure is reported to Sentry, never failing a build. A preview that goes missing afterwards (see below) isn't reported.

GitHub has no Signon login, so the webhook route skips it - the signature is its only gate. Nothing else is needed on integration, where Preview App is served directly by the internet-facing `backend` load balancer. But if an authenticating layer is ever put in front of it, it must let `/webhooks/github` through.

#### Setting up the webhook

GitHub signs every delivery with a secret that it shares with Preview App, so the same value goes in two places: GitHub, and AWS Secrets Manager, where Preview App reads it from.

1. **Generate a secret**, as GOV.UK's [password guidelines](https://docs.publishing.service.gov.uk/kubernetes/creating-a-new-database/password.html) say to (they're written for database passwords, but suit this too): 32 characters, letters and numbers only, so there's nothing special to escape. For example, `pwgen -s 32 1` (`brew install pwgen` on macOS).

2. **Put it in AWS Secrets Manager**, as the secret `govuk/govuk-preview-app/github`, following [Creating a non-database secret](https://docs.publishing.service.gov.uk/kubernetes/manage-app/manage-secrets/#creating-a-non-database-secret) in the GOV.UK developer docs. Use the "Other type of secret" option, with one key/value pair for each of Preview App's GitHub credentials:

   | Key | Becomes | What it's for |
   | --- | --- | --- |
   | `webhook_secret` | `PREVIEW_APP_GITHUB_WEBHOOK_SECRET` | Verifying webhook deliveries (this section). |
   | `deploy_token` | `PREVIEW_APP_GITHUB_DEPLOY_TOKEN` | Showing previews on pull requests as deployments (above). |
   | `read_token` | `PREVIEW_APP_READ_ONLY_GITHUB_TOKEN` | Only lifting the rate limit on reading public repositories (see [Where images come from](#where-images-come-from)). |

   **Create it in all three accounts** - integration, staging and production - not just integration, where Preview App runs. The ExternalSecret that reads it is part of the `external-secrets` chart, which is deployed to every environment, and it can't sync without the secret. The values in staging and production aren't used, as Preview App isn't deployed there, so they can be placeholders. As that page says, give it a description (what it's for, and where to get its value), tag it `added-manually` = `true`, and leave automatic rotation off.

   From there it reaches Preview App by itself: an ExternalSecret (`govuk-preview-app-github`, in [govuk-helm-charts](https://github.com/alphagov/govuk-helm-charts)) copies it into a Kubernetes Secret, and Preview App's web and worker pods get each key as the environment variable above. The ExternalSecret re-syncs hourly, and pods only read their environment when they start - so after changing the secret, wait for it to re-sync, then restart Preview App's pods (`kubectl -n apps rollout restart deployment/govuk-preview-app deployment/govuk-preview-app-worker`). Until `PREVIEW_APP_GITHUB_WEBHOOK_SECRET` is set, every delivery is refused.

3. **Add the webhook to the repository** (Settings → Webhooks → Add webhook; you need to be an admin of it):

   - Payload URL: `https://govuk-preview-app.integration.publishing.service.gov.uk/webhooks/github`
   - Content type: `application/json`
   - Secret: the value from step 1
   - Events: "Let me select individual events", then only "Pull requests"

   GitHub sends a `ping` as soon as it's saved. The webhook's "Recent Deliveries" tab should show it with a `200` response - a `403` means the secret doesn't match what Preview App has.

To change the secret later, change it in both places. Deliveries in between are refused with a `403`, and can be sent again from "Recent Deliveries" (Redeliver).

The repository also needs an app with `create_preview_on_pr_open` in the manifest (see above), or its pull requests are ignored.

#### Trying it locally

Locally Preview App uses a fixed, fake secret, `local-webhook-secret` (`PREVIEW_APP_GITHUB_WEBHOOK_SECRET` in `kubernetes/local/preview-app.yaml`), so you can send it a payload signed with that, with no GitHub involved. With `bin/kind-up` done, define these two shell functions (bash or zsh) once:

```
secret=local-webhook-secret
repo=alphagov/whitehall   # the repository of any app with `create_preview_on_pr_open` in the manifest
url=http://govuk-preview-app.dev.gov.uk:8080/webhooks/github

# webhook <event> <json body>: sends it, signed as GitHub would, and prints the HTTP status
webhook() {
  local signature="sha256=$(printf '%s' "$2" | openssl dgst -sha256 -hmac "$secret" | awk '{print $NF}')"
  curl -s -o /dev/null -w "%{http_code}\n" "$url" \
    -H 'Content-Type: application/json' \
    -H "X-GitHub-Event: $1" \
    -H "X-Hub-Signature-256: $signature" \
    --data "$2"
}

# pr <action>: a minimal pull request event, for the branch `my-branch` of $repo
pr() {
  printf '{"action":"%s","repository":{"full_name":"%s"},"pull_request":{"number":1,"draft":false,"head":{"ref":"my-branch","repo":{"full_name":"%s"}}}}' "$1" "$repo" "$repo"
}
```

Then:

```
webhook ping '{"zen": "Keep it logically awesome."}'   # 200
webhook pull_request "$(pr opened)"                    # 202: a preview of my-branch is created
webhook pull_request "$(pr opened)"                    # 204: it already has one
webhook pull_request "$(pr closed)"                    # 202: it's being removed
```

The status says what happened: `200` for a `ping`, `202` if Preview App did something, `204` if there was nothing to do (or an event it ignores), `400` if the body isn't JSON, and `403` if the signature is missing or wrong - try changing `secret` to see that. Watch the preview appear, and go, on <http://govuk-preview-app.dev.gov.uk:8080/previews>, and the automatic events on its Events page.

`my-branch` isn't a real branch, so the preview it creates can't find an image, and ends up `failed`. To see one built, use a real branch of `$repo` that has an open pull request, whose image has been pushed (see [Previewing a branch](#previewing-a-branch)). Nothing is posted back to GitHub locally, as there's no `PREVIEW_APP_GITHUB_DEPLOY_TOKEN`. To change the secret, edit the ConfigMap in `kubernetes/local/preview-app.yaml` and run `bin/kind-deploy`.

### Routing

`HostRouter` (a Rack middleware) inspects every request's `Host` header: if it matches a `running`, non-dependency preview's hostname (`<slug>.<PREVIEW_APP_BASE_DOMAIN>`), it proxies straight to that preview's Service, never touching Preview App's own routes. Anything else - Preview App's own UI, or an unmatched/stale subdomain - falls through as normal.

A dependency preview is normally internal-only - never hostname-routable, since most (e.g. Publishing API) are unauthenticated, state-mutating APIs. A manifest entry marked `publicly_readable: true` (e.g. Content Store) is the exception: it's routable at a short, randomised hostname (`Preview#generate_public_hostname`), unique to that one instance.

### Access

Viewing a preview needs a real Signon login: `HostRouter` sends anyone without one through `OauthController#continue` first. Signon only lets someone log in to an app at all if they have its `signin` permission, so there are two levels of access:

- **`signin`** - can view any preview.
- **`admin`** - can also use Preview App itself: creating, destroying and otherwise managing previews. Every page except `OauthController` needs it (`ApplicationController#authorise_admin!`).

So that everyone in Signon can view previews without being granted access one by one, set up govuk-preview-app in integration Signon once:

1. Edit its `signin` permission and tick "Default permission added to all new users", so everyone invited from then on gets it.
2. Run `rake "users:grant_application_access[govuk-preview-app]"` in Signon once, to give it to every existing (unsuspended) user.
3. Add an `admin` permission, and grant it to whoever should be able to manage previews.

### Isolation

The `previews` namespace is a security boundary, not just tidiness:

- Preview App's service account can only manage objects in `previews` - not the real apps alongside it in `apps` - and can't read Secrets at all.
- Network policies (`kubernetes/previews/network-policies.yaml`) let previews talk to each other, DNS and the public internet, and let Preview App's web pod in - nothing else. Previews can't reach other namespaces, private address ranges or the cloud metadata service.
- A `ResourceQuota` caps what previews can use between them.

### Sleeping and waking

Every preview stack has to fit in the `previews` namespace's `ResourceQuota` - on integration that's the cost cap (the cluster autoscaler adds nodes for anything within it), and locally it's set to what the single kind node can hold. Before a stack is built or woken, `PreviewCapacity` works out how much memory it needs (from what each of its pods requests) and, if there isn't room, puts the least recently used other stacks to sleep until there is. A stack used in the last 15 minutes is never put to sleep; if that leaves no room, the preview says it's at capacity rather than waiting indefinitely.

The **Resources** page (linked from the header) shows how close previews are to that quota, from the same figures, and what each stack reserves, broken down by its parts (`ResourceUsage`). It reads the quota rather than any setting of its own, so it shows the right limits locally and on integration alike.

Sleeping (`PreviewSleeper`) scales every Deployment and database in a stack to zero, keeping everything else - Services, config, images, and database volumes - so waking it is just scaling back up: no image pulls, migrations or seeds, and everything that had been published into it is still there. Visiting a sleeping preview (or one of its dependencies' public hostnames) shows a self-refreshing "Waking up" page and wakes the whole stack; previews can also be put to sleep or woken from the previews page. "Least recently used" means least recently *interacted with*: each preview records when someone last created, visited, retried, woke, put to sleep or resized it (`Preview#record_interaction!`) - never anything automatic, like a build finishing or a preview being put to sleep to make room. The previews page lists previews by the same thing, most recent first.

A preview waiting for room in the cluster says so in its status, and a failed preview can be retried - its build carries on from where it stopped, reusing whatever had already started.

### Tearing down

Deleting a preview enqueues `PreviewsDestroyJob`, which delegates to `PreviewDestroyer#destroy!` - recursively deleting every dependent preview's Kubernetes objects (and database volume) first, then the preview's own.

### Staying honest about what's actually running

`PreviewReconciler` runs at boot and marks any `running` or `sleeping` preview `failed` if its Deployment or database no longer exists - e.g. after the local kind cluster was recreated. A pod that merely crashed or was rescheduled doesn't count: Kubernetes recreates it by itself.

`InterruptedJobResumer` also runs at boot, in the worker only, and re-queues the build, wake or teardown of any preview whose Sidekiq job was lost part-way - e.g. because Docker Desktop was quit mid-build. Every one of those jobs is safe to re-run from any point.

## Local development

Prerequisites:

- Docker Desktop (or another Docker engine), with ~6GB of memory to spare for a full Whitehall preview.
- [kind](https://kind.sigs.k8s.io/) and kubectl: `brew install kind kubectl`.
- `*.dev.gov.uk` resolving to `127.0.0.1` - the standard GOV.UK dev machine setup. If `curl -sI http://frontend-main.govuk-preview-app.dev.gov.uk` fails to resolve, add a wildcard rule for the whole domain to your dnsmasq config (e.g. `/opt/homebrew/etc/dnsmasq.d/`):

  ```
  address=/dev.gov.uk/127.0.0.1
  ```

Then:

```
bin/kind-up
```

This creates a single-node kind cluster called `govuk-preview-app`, builds Preview App's image, loads it into the cluster, and applies `kubernetes/local` - the same `previews` namespace objects integration uses (`kubernetes/previews`), plus Preview App itself and its own Postgres and Redis in the `apps` namespace, mirroring integration's layout.

Visit <http://govuk-preview-app.dev.gov.uk:8080/previews>. Once a preview reaches "running", it's reachable at its own hostname, e.g. <http://whitehall-main.govuk-preview-app.dev.gov.uk:8080/>.

Preview App listens on `127.0.0.1:8080` rather than port 80 because govuk-docker's own nginx-proxy already holds port 80 on most GOV.UK dev machines, and only one process can bind a given host port - this way both run side by side. On integration there's no port in any URL.

The local quota (`kubernetes/local/kustomization.yaml`) holds one full Whitehall stack, plus a build and other small previews, at a time - anything else is put to sleep to make room, as on integration. Giving Docker Desktop more memory and raising that quota to match lets more stay awake.

After changing Preview App's own code, run `bin/kind-deploy` to rebuild and redeploy it (existing previews keep running). `bin/kind-down` deletes the cluster, every preview and Preview App's database.

To see how much memory each preview stack actually uses, next to what its pods request and their limits, run `bin/preview-usage` (the Resources page only shows what's reserved) (it uses metrics-server, which `bin/kind-up` installs locally).

Every `kubectl` command in these scripts passes `--context kind-govuk-preview-app`, so they can never touch any other cluster. To look around yourself:

```
kubectl --context kind-govuk-preview-app -n previews get pods
```

### Previewing a branch

Any branch whose image has been pushed to GHCR can be previewed locally, exactly as on integration - Preview App never needs the code itself. `main` (and so every dependency) works straight away; other branches need the app's "Build image from PR" workflow to have pushed their image.

### Previewing local code

Code that's never been pushed - including uncommitted changes - can be previewed too:

```
bin/preview-build frontend            # builds ~/govuk/frontend; or pass a path
```

This builds your checkout's own Dockerfile with your local Docker, loads the image straight into the kind cluster (no registry involved), and prints a branch value like `local:my-branch-ab12cd3` (with `-dirty-<timestamp>` if there were uncommitted changes, so each state of your checkout gets its own image). Use that value as the branch when creating a preview of that app. Its dependencies still run `main`, as for any other preview.

`bin/preview-build` takes any app in `config/govuk_apps.yml`; apps sharing a repo share an image, so one Frontend build can be previewed as either `frontend` or `draft-frontend`. Re-run it after further changes, and create a new preview with the new value - an existing preview never changes underneath you.

`local:` images only exist in local development (`PREVIEW_APP_LOCAL_IMAGES`); integration rejects them. Only the tag is ever user-supplied - the image is always `govuk-preview-local/<repo>` - so a `local:` value can't point at an arbitrary image. If a preview names a tag that hasn't been loaded, it fails straight away saying so.

### Running the tests

The specs need Postgres and Redis, like any GOV.UK Rails app - e.g. via govuk-docker, or:

```
docker run -d --rm --name preview-app-test-postgres -p 55432:5432 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17
export RAILS_ENV=test TEST_DATABASE_URL=postgres://postgres@127.0.0.1:55432/govuk_preview_app_test
bin/rails db:setup
bin/rails dartsass:build
bundle exec rspec
```

Kubernetes, GitHub and GHCR are all stubbed with WebMock - the specs never need a cluster.

## Licence

[MIT License](LICENCE)
