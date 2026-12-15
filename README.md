# tumo-flux

## Layout

The `flux-system` Kustomization applies `clusters/production`. That holds the
Flux components, the `cluster-versions` ConfigMap in
`clusters/production/versions.yaml` and three layer Kustomizations defined in
`clusters/production/layers.yaml`:

1. `infrastructure-controllers` applies `clusters/production/infrastructure/controllers`.
   It is ready once the traefik HelmRelease and the cert-manager Kustomization are healthy.
2. `infrastructure-configs` applies `clusters/production/infrastructure/configs`
   after the controllers are ready.
3. `apps` applies `clusters/production/apps` after the configs are ready.

Each layer substitutes `${VARIABLE}` from the `cluster-versions` and
`tumo-flux-config` ConfigMaps.

## Adding a version variable

1. Add a line to `data` in `clusters/production/versions.yaml` in the form
   `MY_CHART_VERSION: 1.2.3 # https://artifacthub.io/packages/helm/<repo>/<chart>`.
   The URL comment lets the update workflow find and bump the version.
2. Use `${MY_CHART_VERSION}` in a manifest that one of the layers applies.

Both changes can merge in one PR. The layers read the ConfigMap on every
reconcile, so no manual patch is needed. Leave the value unquoted, because
the update workflow rewrites it as plain text. CI fails if YAML would read it
as a number, such as `1.2`.

## GitHub Actions runners

Actions Runner Controller (ARC) runs self-hosted runners for the sondresjolyst repos.

- The controller lives in `arc-systems` and only watches the `arc-runners` namespace.
- `ARC_VERSION` sets both the controller chart and the scale set chart. They must match.
- Helm does not upgrade CRDs, so the controller HelmRelease has Flux replace them.
- `ACTIONS_RUNNER_VERSION` sets the runner image tag. GitHub rejects runners that are too old, so the update workflow bumps it.
- One GitHub App is installed on every repo that uses the runners. The tumo-platform bootstrap script creates its secret `arc-github-app` in `arc-runners`.
- Runner pods run as a non-root user without a service account token. They reach only DNS and the public internet.
- Every scale set has the label `tumo-runner`, so a workflow uses `runs-on: tumo-runner`.

### Adding a repo

Add scale sets for private repos only. GitHub advises against self-hosted runners on public repos, because a pull request from a fork could run code on them.

1. Install the GitHub App on the repo.
2. Add a HelmRelease in `components/third-party/tumo-runner`, named `<repo>-tumo-runner`, with only `githubConfigUrl` in its values. Copy `helmRelease-treeclicker.yaml`.
3. List the file under `resources` in `components/third-party/tumo-runner/kustomization.yaml`. The shared values come from `helmRelease.yaml` there.
