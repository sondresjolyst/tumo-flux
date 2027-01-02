# tumo-flux

## Layout

The `flux-system` Kustomization applies `clusters/production`. That holds the
Flux components, the `cluster-versions` ConfigMap in
`clusters/production/versions.yaml`, the `cluster-settings` ConfigMap in
`clusters/production/settings.yaml` and three layer Kustomizations defined in
`clusters/production/layers.yaml`:

1. `infrastructure-controllers` applies `clusters/production/infrastructure/controllers`.
   It is ready once the traefik HelmRelease and the cert-manager Kustomization are healthy.
2. `infrastructure-configs` applies `clusters/production/infrastructure/configs`
   after the controllers are ready.
3. `apps` applies `clusters/production/apps` after the configs are ready.

Each layer substitutes `${VARIABLE}` from the `cluster-versions`,
`cluster-settings` and `tumo-flux-config` ConfigMaps.

`clusters/production/secrets.yaml` adds the `tumo-platform` GitRepository and
the `secrets` Kustomization. It applies `secrets/production` from that
repository and decrypts it with SOPS and the `sops-age` Secret. It runs as the
`secrets-reconciler` ServiceAccount, which may only get, create and patch
Secrets. It substitutes no variables and no layer depends on it.

The manifests live in `components`. Our own apps are in `components/apps`.
Everything else is in `components/third-party`. What only production sets
lives in `clusters/production/overlay`, with the same two folders. A layer
lists component folders as resources and overlay files as patches.
`components/prune-disabled` keeps Flux from deleting namespaces and volumes.
All three layers use it.

## Adding a version variable

1. Add a line to `data` in `clusters/production/versions.yaml` in the form
   `MY_CHART_VERSION: 1.2.3 # https://artifacthub.io/packages/helm/<repo>/<chart>`.
   The URL comment lets the update workflow find and bump the version.
   Add `max-minor-step=N` after an ArtifactHub URL to bump at most N minor
   versions at a time.
2. Use `${MY_CHART_VERSION}` in the chart source under `components` or in the
   overlay. That is `spec.ref.tag` of an OCIRepository or
   `spec.chart.spec.version` of a HelmRelease.

Merge step 1 in its own PR first and let Flux apply it. Then merge step 2. A
layer that builds before the key exists fills in an empty value. Leave the
value unquoted, because the update workflow rewrites it as plain text. CI
fails if YAML would read it as a number, such as `1.2`.

## Adding an app

An app of our own with a dev and a prod release, such as `garge-api` in the
product `garge`:

1. Put the HelmRelease in `components/apps/<app>` with a `kustomization.yaml`
   that lists it. Give it no namespace.
2. List `../../<app>` under `resources` in
   `components/apps/<product>/dev/kustomization.yaml` and in
   `prod/kustomization.yaml`. These set the namespace. A new product also
   needs a `namespace.yaml`, a `kustomization.yaml` that lists it with `dev`
   and `prod`, and a line under `resources` in
   `clusters/production/apps/kustomization.yaml`.
3. Put the production values in `clusters/production/overlay/apps/<app>`.
   `helmRelease.yaml` holds what dev and prod share. `helmRelease-dev.yaml`
   and `helmRelease-prod.yaml` hold what differs. List them under `patches`
   in `clusters/production/apps/kustomization.yaml`.
4. Add the chart version as described above.
5. Add a new namespace to `clusters/production/notifications.yaml`. CI fails
   without it.

## Storage classes

Four democratic-csi releases provision volumes on the NAS. Each has one
StorageClass and one config secret, which must exist before the release
installs. The `secrets` Kustomization applies the config secrets and
`iscsi-chap` from tumo-platform. `scripts/democratic-csi/bootstrap.sh` in
tumo-platform sets up the NAS.

- `nfs` comes from the first release, `democratic-csi`. Its datasets stay on
  the NAS when a PVC is deleted. Its config secret is `api-key-secret`.
- `nfs-scratch` comes from the second release, `democratic-csi-scratch`. Its
  datasets have ZFS sync turned off, which makes small writes fast. Use it
  only for data that can be lost. Its config secret is
  `api-key-secret-scratch`.
- `iscsi-scratch` comes from the third release, `democratic-csi-iscsi`, with
  the `freenas-api-iscsi` driver. Use it only for data that can be lost. Its
  config secret is `api-key-secret-iscsi`. The nodes need the iSCSI
  initiator, which Ubuntu ships.
- `iscsi` comes from the fourth release, `democratic-csi-iscsi-persistent`,
  with the same driver, portal and initiator group. It is for data worth
  keeping. Its zvols keep the ZFS default sync and stay on the NAS when a PVC
  is deleted. Its config secret is `api-key-secret-iscsi-persistent`.
- Both iSCSI releases log in with CHAP. The user and secret come from the
  Secret `iscsi-chap`. Both releases fail to reconcile until it exists.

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
  `secrets` Kustomization applies its secret `arc-github-app` in
  `arc-runners`.
- Runner pods run as a non-root user without a service account token. They
  reach only DNS and the public internet.
- Each runner pod gets an iSCSI block volume from the `iscsi-scratch`
  StorageClass at `/home/runner/_work`. The node formats it ext4. It is
  created when the job's pod is scheduled and deleted with the pod. Local disk
  only holds the container layer and logs. The runners use no other
  StorageClass.
- The runner puts `/tmp`, the tool cache and the Gradle, npm, XDG and Android
  SDK caches on the work volume, through mounts and environment variables.
  Workflows need no settings for it.
- If the NAS or democratic-csi is down, runner pods stay Pending and jobs wait
  until GitHub times them out.
- Each repo's main scale set has the label `tumo-runner`, so a workflow uses
  `runs-on: tumo-runner`.
- Each repo also has a light scale set, `<repo>-tumo-runner-light`, with the
  label `tumo-runner-light`. It is for jobs that need no Postgres, Gradle,
  firmware or image build, such as release-please, review requests and lint.
  Its pods get 1 CPU and 2Gi of memory, and up to 4 run at a time.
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
2. Add a file in `components/third-party/tumo-runner` with two HelmReleases,
   `<repo>-tumo-runner` and `<repo>-tumo-runner-light`, with only
   `githubConfigUrl` in their values. Copy `helmRelease-treeclicker.yaml`.
3. List the file under `resources` in
   `components/third-party/tumo-runner/kustomization.yaml`. The shared values
   come from `helmRelease.yaml` there.
