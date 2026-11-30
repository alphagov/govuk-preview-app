# Emergency Banner

The cluster can be used to test the configMap version of the emergency banner. This relies on a configMap being made in the cluster. In our EKS clusters, Whitehall creates the empty configMap on boot if it's not present. But here we make the configMap at cluster startup (it's defined in [/kubernetes/previews/govuk-apps-emergency-banner.yaml](/kubernetes/previews/govuk-apps-emergency-banner.yaml)) so that we can run frontend apps that rely on it without starting up Whitehall.

The configMap is shared by the entire namespace, so you can test it with two minimum stack previews - one for Whitehall, one for Frontend.

## Editing the banner locally

1. Edit the emergency banner in your Whitehall preview app
2. Rollout-Restart the Frontend deploy: `kubectl --context kind-govuk-preview-app -n previews rollout restart deploy/<your deploy>`

## Editing the banner in EKS Integration

1. Edit the emergency banner in the Whitehall preview app
2. Assume a `fulladmin` role (you must be fulladmin for rollout restart): `eval $(gds aws govuk-integration-fulladmin -e --art 1h)`
2. Rollout-Restart the Frontend deploy: `kubectl -n previews rollout restart deploy/<your deploy>`

The banner should now be visible in Frontend.
