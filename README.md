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
   The URL comment lets the update workflow find and bump the version. For an
   ArtifactHub chart, `max-minor-step=N` after the URL limits each bump to N
   minor versions above the version on main.
2. Use `${MY_CHART_VERSION}` in a manifest that one of the layers applies.

Both changes can merge in one PR. The layers read the ConfigMap on every
reconcile, so no manual patch is needed. Leave the value unquoted, because
the update workflow rewrites it as plain text. CI fails if YAML would read it
as a number, such as `1.2`.

## Calico

Calico is the pod network. The `calico` HelmRelease installs the Tigera
operator, which runs Calico in `calico-system`. A new cluster gets Calico from
`scripts/calico/bootstrap.sh` in tumo-platform before `flux bootstrap`.

Do not add retries, rollback or pruning to this HelmRelease. A Helm uninstall
takes the pod network down.

`CALICO_VERSION` has `max-minor-step=2`, because Calico upgrades at most two
minor versions at a time. After each Calico bump, check that
`kubectl get tigerastatus` shows every component Available.

## GitHub Actions runners

Actions Runner Controller (ARC) runs self-hosted runners for the sondresjolyst
repos.

- The controller lives in `arc-systems` and only watches the `arc-runners`
  namespace.
- `ARC_VERSION` sets both the controller chart and the scale set chart. They
  must match.
- Helm does not upgrade CRDs, so the controller HelmRelease has Flux replace
  them.
- Runner pods use `ghcr.io/sondresjolyst/tumo-runner`. It is the stock
  actions-runner image plus a C toolchain, build-essential and pkg-config. It
  is built from `sondresjolyst/tumo-runner-image` and holds nothing
  app-specific. Its tag follows the runner version. GitHub rejects runners that
  are too old, so Renovate bumps the tag and digest in the shared runner
  values.
- One GitHub App is installed on every repo that uses the runners. The
  tumo-platform bootstrap script creates its secret `arc-github-app` in
  `arc-runners`.
- Runner pods run as a non-root user without a service account token. They
  reach only DNS and the public internet.
- Each runner pod gets an iSCSI block volume from the `iscsi-scratch`
  StorageClass at `/home/runner/_work`. The node formats it ext4. It is
  created when the job's pod is scheduled and deleted with the pod. Local disk
  only holds the container layer and logs.
- `iscsi-scratch` comes from a third democratic-csi release,
  `democratic-csi-iscsi`, with the `freenas-api-iscsi` driver. Use it only for
  data that can be lost. Its config secret `api-key-secret-iscsi` comes from a
  tumo-platform bootstrap script. It must exist before `democratic-csi-iscsi`
  installs. The nodes need the iSCSI initiator, which Ubuntu ships.
- `nfs-scratch` comes from a second democratic-csi release,
  `democratic-csi-scratch`. Its datasets have ZFS sync turned off, which makes
  small writes fast. Use it only for data that can be lost. Its config secret
  `api-key-secret-scratch` comes from `scripts/democratic-csi/bootstrap.sh` in
  tumo-platform. It must exist before `democratic-csi-scratch` installs. The
  runners no longer use it.
- The runner puts `/tmp`, the tool cache and the Gradle, npm, XDG and Android
  SDK caches on the work volume, through mounts and environment variables.
  Workflows need no settings for it.
- If the NAS or democratic-csi is down, runner pods stay Pending and jobs wait
  until GitHub times them out.
- Every scale set has the label `tumo-runner`, so a workflow uses
  `runs-on: tumo-runner`. The treeclicker trial sets carry their own labels,
  `tumo-runner-cpu4` and `tumo-runner-cpu6`.
- ARC sends `scaleSetLabels` to GitHub only when it creates a scale set. To
  change a label, delete the scale set's HelmRelease and add it again.

### Upgrading ARC

A patch bump of `ARC_VERSION`, such as 0.15.1 to 0.15.2, needs nothing extra.
A minor bump, such as 0.15 to 0.16, is merged by hand:

1. Suspend the scale set HelmReleases in `arc-runners` with
   `flux suspend helmrelease <name> -n arc-runners`.
2. Merge the bump.
3. Wait until the `arc-controller` HelmRelease in `arc-systems` is ready.
4. Resume the scale set HelmReleases with `flux resume helmrelease`.

### Adding a repo

Add scale sets for private repos only. GitHub advises against self-hosted
runners on public repos, because a pull request from a fork could run code on
them.

1. Install the GitHub App on the repo.
2. Add a HelmRelease in `components/third-party/tumo-runner`, named
   `<repo>-tumo-runner`, with only `githubConfigUrl` in its values. Copy
   `helmRelease-treeclicker.yaml`.
3. List the file under `resources` in
   `components/third-party/tumo-runner/kustomization.yaml`. The shared values
   come from `helmRelease.yaml` there.
