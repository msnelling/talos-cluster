# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Talos Linux Kubernetes cluster with full GitOps management via ArgoCD. Supports single-node and multi-node topologies. All cluster components are deployed as **wrapper Helm charts** and managed declaratively through git.

**Stack:** Talos v1.15.0, Kubernetes v1.36.5, Cilium CNI, Traefik (Gateway API), cert-manager, Longhorn, ArgoCD, Cloudflare Tunnel

## Commands

### Bootstrap
```bash
task setup    # Full cluster bootstrap for all nodes defined in vars.yaml
```

### Individual Component Install/Upgrade
```bash
task components:cilium           # Install/upgrade Cilium CNI (kube-system)
task components:gateway-api      # Install/upgrade the Gateway API CRDs (also runs as the first step of components:traefik)
task components:traefik          # Install/upgrade Traefik (traefik namespace)
task components:cert-manager     # Install/upgrade cert-manager (cert-manager namespace)
task components:longhorn-secret  # Create Longhorn S3 backup secret
task components:cloudflared-secret # Create Cloudflare Tunnel token secret (cloudflared namespace)
task components:argocd           # Create ArgoCD secrets; Helm-install ArgoCD only if it doesn't manage itself yet
task components:argocd-secrets   # Create/update the repo key and GitHub OAuth secrets (argocd namespace)
task components:db3000-secrets   # Create db3000 media app secrets
task components:gitea-secrets    # Create Gitea admin + config secrets (gitea namespace)
task components:cnpg-secrets     # Create CNPG S3 backup + pgAdmin credentials (cnpg-cluster namespace)
task components:cnpg-role-secrets # (internal) Create CNPG managed role password secrets — runs automatically as dep of db3000-secrets/gitea-secrets/silo-secret
task components:renovate-secret  # Create Renovate GitHub App secret
task components:runner-token     # Create Gitea runner registration token secret (gitea-runner namespace)
task components:github-runner-secret  # Create GitHub App secret for ARC runners (github-arc-runner namespace)
task components:monitoring-secrets    # Create SMTP and Grafana admin secrets (monitoring namespace)
task components:recyclarr-secret      # Create Recyclarr API key secret (db3000 namespace)
task components:plex-secret           # Create Plex token secret for the plex-audio-tracks CronJob (db3000 namespace)
task components:silo-secret           # Create the Silo encryption key, CNPG connection, and S3 settings (db3000 namespace)
```

Each Helm component task runs: `helm repo add` → `helm dependency build` → `helm upgrade --install` with `--force-conflicts` (required for Helm 4 SSA compatibility with ArgoCD).

### Secret Creation Convention

Secrets in `taskfiles/components.yaml` use heredoc + `stringData` piped to `kubectl apply -f -` (not `--from-literal` CLI args) so values never appear in the process table. Helm secret values use `--values /dev/stdin` with a heredoc instead of `--set`. Follow this pattern for any new secrets.

### Day-2 Operations
```bash
task day2:upgrade-talos   # Rolling Talos upgrade across all nodes
task day2:upgrade-k8s     # Upgrade Kubernetes (cluster-wide)
task day2:join-node -- <name>  # Join a new node to the existing cluster
task day2:reboot          # Rolling reboot across all nodes
task day2:reset           # Wipe all nodes (DESTRUCTIVE, prompts for confirmation)
task reconfigure          # Re-patch and apply Talos config changes to all nodes
```

After ArgoCD is running, component upgrades go through git: bump the version in `Chart.yaml`, push to `main`, ArgoCD auto-syncs.

### Utilities
```bash
task utility:status       # Cluster health check (Talos + kubectl + Cilium)
task utility:dashboard    # Interactive Talos dashboard
task utility:disks        # List disks on all nodes (useful before first install)
task utility:links        # List network interfaces on all nodes
task setup:download       # Download Talos secure-boot ISO from Image Factory
task setup:kubeconfig     # Retrieve and merge kubeconfig
```

### Database (CNPG PostgreSQL)
```bash
task db:status          # Show cluster health and backup status
task db:backup          # Trigger an on-demand backup
task db:backups         # List all backups with status
task db:prune-backups   # Delete failed Backup records older than the recovery window
task db:psql            # Open interactive psql shell on the primary
task db:restore         # Full restore: pre-flight → delete → recover → resume ArgoCD
                        # Usage: task db:restore [-- "2026-02-26T14:30:00+00:00"]
task db:restore-verify  # Non-destructive DR test: restore to temp cluster, validate, cleanup
                        # Usage: task db:restore-verify [-- "2026-02-26T14:30:00+00:00"]
```

`db:restore` runs pre-flight checks (backup exists, WAL health, PITR validation), generates the recovery manifest from the Helm chart via `helm template` + `yq`, then performs the restore. On timeout, ArgoCD remains paused for manual investigation.

`db:restore-verify` restores to a temporary single-instance cluster, validates database connectivity, reports timing, and cleans up automatically. Production cluster is never touched.

### Taskfile Structure

Tasks are split into domain-grouped files under `taskfiles/` with namespaced includes:
- `taskfiles/setup.yaml` -- cluster provisioning (download, generate, patch, apply, bootstrap, kubeconfig)
- `taskfiles/components.yaml` -- Helm component installs and secrets (cilium, gateway-api, traefik, cert-manager, longhorn-secret, cloudflared-secret, argocd, gitea-secrets, cnpg-secrets, db3000-secrets, renovate-secret, recyclarr-secret, plex-secret, silo-secret; cnpg-role-secrets is internal, runs as dep of gitea-secrets/db3000-secrets)
- `taskfiles/day2.yaml` -- ongoing operations (upgrade-talos, upgrade-k8s, join-node, reboot, reset)
- `taskfiles/database.yaml` -- CNPG PostgreSQL operations (status, backup, restore, psql)
- `taskfiles/utility.yaml` -- diagnostics (status, dashboard, disks, links, plex-audio-tracks)

Root `Taskfile.yaml` holds global vars, shared precondition helpers (`_require-nodes`, `_require-helm`), and top-level orchestration tasks (`setup`, `reconfigure`).

### Bootstrap vs ArgoCD-Managed Components

Only components that must exist before ArgoCD belong in the Taskfile bootstrap chain (Cilium, Traefik, cert-manager). ArgoCD owns namespace creation for all other components via `CreateNamespace=true`. Secret tasks (e.g., `longhorn-secret`, `gitea-secrets`) run after ArgoCD has synced and created the target namespaces. The bootstrap sequence waits for ArgoCD to create namespaces before populating secrets. ArgoCD handles CRD-before-CR ordering natively, which avoids Helm's inability to install custom resources alongside the CRDs that define them.

## Architecture

### Wrapper Helm Chart Pattern

Every component under `cluster/apps/<name>/` is a self-contained Helm chart wrapping an upstream dependency:

```
cluster/apps/<name>/
  Chart.yaml        # Declares upstream chart as dependency with pinned version
  values.yaml       # Config nested under dependency name (e.g., cilium:, traefik:, argo-cd:)
  templates/        # Optional raw K8s manifests deployed alongside the dependency
```

**Values nesting is mandatory** — Helm scopes values to the dependency alias. A Traefik value goes under `traefik:`, Cilium under `cilium:`, ArgoCD under `argo-cd:`.

### Local Library Chart (media-app)

Media apps under `cluster/apps/` use a shared library chart at `cluster/lib/media-app/` as a file dependency (`repository: "file://../../lib/media-app"`). This provides reusable Deployment, Service, ConfigMap, PVC, and HTTPRoute templates. Values are nested under `media-app:`.

### ArgoCD GitOps Flow

**App-of-apps pattern** organizes applications into groups. Group charts under `cluster/groups/<group>/` template Application CRs for their member apps. The argocd chart creates one parent Application per group (`app-networking`, `app-platform`, `app-services`, `app-data`, `app-db3000`, `app-games`, `app-observability`).

```
cluster/groups/<group>/
  Chart.yaml              # Standalone chart, no dependencies
  values.yaml             # App list, autoSync toggle, repo config
  templates/
    applications.yaml     # Renders Application CRs from app list
    namespace.yaml        # (db3000 only) Namespace with PodSecurity labels
```

**Adding a new app:** Add an entry to the group's `values.yaml` and create the app chart. Push to git.

**ArgoCD self-management** is handled separately via a dedicated `Application` resource with `prune: false` to prevent ArgoCD from ever deleting its own resources.

**Sync policy:** All apps use auto-sync + self-heal + ServerSideApply. Non-ArgoCD apps also have prune enabled.

### Networking Stack

```
Client → DNS (*.xmple.io → 10.1.1.60) → Cilium LB-IPAM (L2 announcement)
  → Traefik Service (80/443) → Traefik container (8000/8443)
  → HTTPRoute matching → Backend Service

Internet → Cloudflare edge (proxied CNAME → <tunnel-id>.cfargotunnel.com)
  → cloudflared (outbound-only tunnel) → Backend Service
```

- **cloudflared** publishes the hostnames listed under `ingress` in `cluster/apps/cloudflared/values.yaml` to the internet. The LAN never sees those public records: AdGuard forwards `xmple.io` to the router, which answers with the internal `10.1.1.60`, so the same hostname reaches Traefik on the LAN and the tunnel from outside.

- **Cilium** provides LoadBalancer IPs via LB-IPAM + L2 announcements (no MetalLB needed)
- **Traefik** is the Gateway API controller; shared wildcard Gateway in traefik namespace
- **HTTPRoutes must specify `sectionName: websecure`** in parentRefs to bind only to the HTTPS listener. HTTP-to-HTTPS redirect is handled by a dedicated HTTPRoute on the `web` listener using a `RequestRedirect` filter (standard Gateway API pattern).
- **cert-manager** watches Gateway annotations and auto-creates wildcard certificates via Cloudflare DNS-01

### Configuration

`vars.yaml` (git-ignored) holds cluster config: node list (name, IP, role, disk, interface), Talos/K8s versions, optional control plane VIP, and secrets. See `vars.yaml.example` for structure. Nodes default to `controlplane` role (mixed mode — runs both control plane and workloads). Set `role: worker` for dedicated worker nodes. Set `schedulable: false` on a control plane node to apply a `NoSchedule` taint, preventing workload pods from being scheduled on it. Defaults to `true`. Set `control_plane_vip` when using multiple control plane nodes. Helm chart versions are pinned in each app's `Chart.yaml`, not in `vars.yaml`.

`factory.yaml` defines the custom Talos image with extensions (Tailscale, Intel microcode, i915 GPU firmware, iSCSI, util-linux-tools).

## Working with ArgoCD

**Always push changes to git before expecting ArgoCD to sync them.** ArgoCD reads from the remote repo, not local files. Modifying resources locally while ArgoCD syncs old code from git causes conflicts and prune cascades.

**To diagnose OutOfSync resources:** `kubectl get application -n argocd -o json` and parse for resources where `status != "Synced"`. Then compare the live object (`kubectl get <kind> <name> -n <ns> -o yaml`) against the rendered template (`helm template`) to identify API server defaults causing drift.

**To make breaking ArgoCD changes safely:**
1. `kubectl scale statefulset argocd-application-controller -n argocd --replicas=0`
2. Delete any old resources from the cluster that will be replaced (e.g., ApplicationSets, Applications)
3. Make changes, commit, push to git
4. `kubectl scale statefulset argocd-application-controller -n argocd --replicas=1` — the `argocd` Application syncs the new chart from `main`

**Helm installs ArgoCD only at bootstrap.** From then on the `argocd` Application owns the chart, and resources added by later chart versions carry no Helm ownership metadata, so `helm upgrade` on a running cluster fails with `exists and cannot be imported into the current release`. `task components:argocd` therefore skips the install once that Application exists (Taskfile `status:`) and only refreshes secrets. If the self-app itself can't sync, apply the chart under the controller's own field manager so ownership stays single: `helm template argocd cluster/apps/argocd -n argocd --api-versions argoproj.io/v1alpha1/Application --api-versions argoproj.io/v1alpha1/AppProject | kubectl apply --server-side --field-manager=argocd-controller --force-conflicts -f -`. The stale `argocd` Helm release (`helm list -n argocd`) is a bootstrap leftover: never `helm uninstall` it, as that deletes ArgoCD. Credentials stay out of Helm values: Dex reads GitHub OAuth from the `argocd-dex-github` Secret via `$argocd-dex-github:<key>` in `dex.config`, which ArgoCD resolves only for Secrets labelled `app.kubernetes.io/part-of: argocd`.

**Replacing resource generators (ApplicationSets, app-of-apps charts):** Always delete the old generator from the cluster before removing its discovery sources from git. If you remove discovery files (e.g., config.json) while the old generator is still running, it will interpret "zero sources" as "delete all generated resources" and cascade-delete everything it manages — including CNI, ingress, and storage.

**After reinstalling Cilium**, restart pods in other namespaces — they get stale network identities causing "operation not permitted" TCP errors. Do this **drain-aware, one node at a time** for namespaces with attached storage; an uncontrolled `instance-manager` restart on a node holding Longhorn volumes will tear down iSCSI sessions, abort EXT4 journals on the host, and crash the node (see `docs/plans/2026-04-27-cilium-iscsi-cascade-postmortem.md`). Order:
1. `kubectl rollout restart deployment -n argocd` (no attached storage — safe immediately)
2. For each node N in turn:
   - `kubectl cordon N && kubectl drain N --ignore-daemonsets --delete-emptydir-data --force`
   - `kubectl delete pod -n longhorn-system -l app=longhorn-manager --field-selector spec.nodeName=N`
   - Wait until `kubectl get volumes.longhorn.io -A` shows no `attached`/`unknown` instances on N
   - `kubectl uncordon N`

**To reinstall cert-manager**, delete both stale webhook configurations first (`kubectl delete validatingwebhookconfiguration cert-manager-webhook && kubectl delete mutatingwebhookconfiguration cert-manager-webhook`), then wait ~15s after install for cainjector to populate CA bundles before retrying.

### App Groups

Apps are organized into groups via charts under `cluster/groups/` (networking, platform, services, data, db3000, games, observability). Each group is an ArgoCD Application that renders child Application CRs.

**Pause a group for maintenance:**
1. Open group app (e.g., `app-db3000`) in ArgoCD UI
2. App Details → Parameters → override `autoSync` = `false`
3. Click Sync

**Resume after maintenance:**
1. Open group app → Parameters → remove `autoSync` override
2. Click Sync

### Observability

Grafana is exposed at `grafana.xmple.io`. Prometheus, Alertmanager, and Loki are cluster-internal only.

Talos kernel and service logs are forwarded via `machine.logging` (`patches/logging.yaml`) to the Alloy DaemonSet, which ships them to Loki. This ensures pre-crash kernel messages are preserved even if a node hard-locks.

After deploying the observability stack, apply the logging patch with `task reconfigure` (requires node reboot for the patch to take effect).

## Helm Chart Versions

**Never guess chart versions.** Always verify with `helm search repo <chart> --versions | head` or check the upstream GitHub releases page. Use `helm repo update` first if results seem stale.

**`Chart.lock` and `charts/*.tgz` are gitignored** (`.gitignore`: `**/Chart.lock`, `**/charts/`). ArgoCD resolves dependencies from `Chart.yaml` at sync time, so a stale local `charts/*.tgz` makes `helm template` render the *old* subchart version — verify what's actually deployed with `kubectl`, not local render. To change a pinned dependency version, run `helm dependency update` (regenerates the lock from `Chart.yaml`); `helm dependency build` reuses the stale lock.

**Renovate's helm-values manager only extracts an image whose parent key ends in `image`** (`image:`, `initImage:`), so a block under `runner:` or `dind:` is invisible however complete it is. For those, put `# renovate: datasource=docker depName=<registry>/<repository>` on the line directly above `tag:`; the regex custom manager in `renovate.json` reads it. Don't annotate an `image:` block, or the image is extracted twice. **Within an `image:` block, helm-values also needs `repository` (and optional `registry`) beside `tag`.** When overriding a subchart's default image tag, restate `registry`/`repository` next to `tag` — a bare `tag:` is invisible to Renovate and the pin silently goes stale.

## Design Documents

Architecture decisions and rationale are in `docs/plans/` (date-prefixed markdown). Read the relevant design doc before modifying a component.

New design specs and implementation plans go in `docs/plans/` too, and stay there while the branch is open. When the work ships, its plans move to `docs/plans/archive/`. Design docs this file links to are reference material, not plans, and stay in `docs/plans/`.

## Critical Gotchas

**Never commit directly to `main`.** Always create a feature branch first (`git checkout -b feat/<name>` or `fix/<name>`), do the work there, then open a PR. This includes design docs, plans, and any other changes.

**Commit messages use Conventional Commits with a scope:** `<type>(<scope>): <imperative summary>`, e.g. `feat(gitea): upgrade to Gitea 28.1.0` or `fix(renovate): stop automerging Longhorn`. The scope is the app or area (`gitea`, `talos`, `deps`). PRs are squash-merged, and GitHub appends ` (#N)` to the subject.

**Gateway listener ports must be container ports (8000/8443), not service ports (80/443).** Traefik maps entrypoints by container port internally.

**Gateway API CRDs come from the `gateway-api` app, not the Traefik chart**, which ships only Traefik's own CRDs. The app wraps `wiremind/gateway-api-crds`, a community chart whose version is the Gateway API bundle version and which always renders the experimental channel. The channel is load-bearing: Traefik 3.7 watches `TCPRoute` (Gitea SSH) as `v1alpha2`, which the standard-channel v1.6 CRDs do not serve, and with `experimentalChannel: true` a version it cannot watch stops the whole Gateway provider from starting — every HTTPRoute goes down, not just the TCPRoute, and nothing is logged. Renovate therefore never automerges this chart (`renovate.json`). Before merging a bump, check the Gateway API version the deployed Traefik supports (the Kubernetes Gateway section of Traefik's migration notes) and that the new bundle still serves what Traefik watches: `helm template cluster/apps/gateway-api | yq 'select(.metadata.name == "tcproutes.gateway.networking.k8s.io") | .spec.versions[] | select(.served) | .name'`. The bundle's `safe-upgrades` ValidatingAdmissionPolicy rejects bundles older than v1.5 and experimental CRDs applied over standard ones. Deleting the `gateway-api` Application cascades to the CRDs and with them every Gateway and route in the cluster; remove its finalizer first. See `docs/plans/2026-09-30-gateway-api-crds-design.md`.

**`task reconfigure` regenerates the base config from `generated/secrets.yaml` and `vars.yaml` on every run**, so both must match the live cluster. Keep `kubernetes_version` in `vars.yaml` in step with `kubectl get nodes`, or a reconfigure rolls the kubelet and control plane back. After `talosctl rotate-ca`, copy the new CA into `generated/secrets.yaml`, or the next reconfigure restores the old one and locks out the new `talosconfig`. Check first that `talosctl apply-config --dry-run` shows only the change you intended; its diff contains cluster keys, so don't paste it anywhere.

**Nodes must not inherit the DHCP search domain** (`patches/dns.yaml`, a `ResolverConfig` document with `searchDomains.domains: [cluster.local]`). Pods copy the node's search list with `ndots:5`, so a leaked `xmple.io` suffix makes every external lookup query `<name>.xmple.io` first — several extra upstream queries per resolution, enough to trip a LAN resolver's rate limit, and musl images treat that empty NOERROR as a final "no usable address". The override must be non-empty: Talos drops `domains: []` on write (siderolabs/talos#14263) and the old `machine.network.disableSearchDomain` only covers the hostname-derived suffix. `cluster.local` is already in every pod's list and kubelet de-duplicates it. Applied with `task reconfigure` (no reboot); pods created before the change keep the old search list until restarted.

**Cilium on Talos requires KubePrism** (`k8sServiceHost: localhost`, `k8sServicePort: 7445`) because the API server isn't network-routable during CNI bootstrap.

**cert-manager Gateway API support** requires file-based `ControllerConfiguration` with `enableGatewayAPI: true` — the feature gate approach is deprecated.

**Helm 4 uses Server-Side Apply by default.** All `helm upgrade` commands need `--force-conflicts` when ArgoCD also manages the same resources via SSA.

**Never use `helm.sh/hook` annotations on resources ArgoCD manages.** `helm template` (used by ArgoCD to compute desired state) skips hook resources, causing ArgoCD to prune them.

**API server defaults on Gateway API resources** (group, kind, weight, path match) must be explicitly specified in templates, otherwise ArgoCD sees permanent drift.

**Longhorn on Talos requires kubelet extra mount** for `/var/lib/longhorn` — the patch in `patches/longhorn.yaml` must be applied and the node rebooted before Longhorn install.

**The kubelet stays in the `v1alpha1` config document** (`patches/kubelet.yaml`) while everything else uses the v1.15 documents. `KubeletConfig` has no `extraMounts`, and Talos rejects a config that sets both. Besides Longhorn, the CNPG and Gitea runner `local` PVs need the `/var/openebs/local` mount (`patches/local-path-provisioner.yaml`).

**Two Talos hardening defaults are switched off in `patches/defaults.yaml`** until they have been tested with Longhorn: `workloadIsolation`, which moves the kubelet and pods into their own PID and mount namespace, and `mount.secure` on `EPHEMERAL`, which mounts `/var` with `nosuid,nodev`.

**After reinstalling Longhorn**, existing PVCs may need manual reattachment if the volume data still exists on disk.

**Changing Longhorn `defaultReplicaCount` only affects new volumes.** Scale existing volumes with: `kubectl patch volumes.longhorn.io <name> -n longhorn-system --type merge -p '{"spec":{"numberOfReplicas":3}}'`

**StorageClass `parameters` are immutable.** Changing a field like `dataLocality` or `numberOfReplicas` on an existing StorageClass can't be applied in place — the API rejects it with `field is immutable` and ArgoCD sync fails on that resource. To roll out the change, delete and recreate the SC (`kubectl delete sc <name>`, then sync); existing PVs/PVCs are unaffected (they reference their bound PV, not the SC), and the new parameter applies only to *new* volumes. After the delete, a `refresh` alone won't recover it — auto-sync sits in failure backoff, so trigger an explicit sync (`kubectl patch application <app> -n argocd --type merge -p '{"operation":{"sync":{}}}'`). To apply the new value to existing volumes immediately, patch each `volumes.longhorn.io` directly.

**Longhorn v1.11.0 chart moved backup settings** from `defaultSettings.backupTarget` to `defaultBackupStore.backupTarget`. Always run `helm show values` to verify value paths when adding or upgrading charts.

**Longhorn recurring backups use opt-in via the `longhorn-backup` group**, not the `default` group (which is a catch-all for unlabeled volumes). The default `longhorn` StorageClass includes this group via `persistence.recurringJobSelector`. The CNPG `longhorn-single-replica` StorageClass omits it, so CNPG volumes are naturally excluded. When adding new volumes that should be backed up, ensure they use the default `longhorn` StorageClass or manually label them with `recurring-job-group.longhorn.io/longhorn-backup=enabled`.

**Longhorn on ArgoCD requires `preUpgradeChecker.jobEnabled: false`** — the pre-upgrade job uses Helm hooks which ArgoCD skips, causing sync failures.

**A Longhorn upgrade stalls while any node is NotReady.** The new `longhorn-manager` refuses to start until every old-version manager pod is gone, and `longhorn-driver-deployer` foreground-deletes the `longhorn-csi-plugin` DaemonSet before recreating it. Pods on a dead node stay `Terminating` forever, so both wait indefinitely: the manager crash-loops on `timed out while waiting for old Longhorn manager pods to be fully removed`, the deployer on `foreground deletion of daemon set longhorn-csi-plugin timed out`, and CSI is gone from every node. Attached volumes keep serving, but nothing can attach, detach or provision. Renovate therefore never automerges Longhorn (`renovate.json`); merge its PRs only when `kubectl get nodes` is all Ready. To recover a stalled upgrade, first confirm the dead node's containerd is down (`talosctl -n <ip> containers` refuses) and it holds no replicas (`kubectl get replicas.longhorn.io -n longhorn-system -o json | jq -r '.items[].spec.nodeID' | sort | uniq -c`). Then force-delete its `longhorn-manager-*` and `longhorn-csi-plugin-*` pods (`--force --grace-period=0`) and `kubectl rollout restart` the `csi-attacher`/`csi-provisioner`/`csi-resizer`/`csi-snapshotter` deployments to skip their crash-loop backoff. Finally, delete the failed `longhorn-post-upgrade` Job and trigger an explicit sync of the `longhorn` Application.

**ArgoCD reaches GitHub over SSH on port 443** (`ssh://git@ssh.github.com:443/msnelling/talos-cluster.git`), not `github.com:22`. The UniFi gateway's IPS blocked one node's flows to `github.com:22` after the burst of fetches that follows a merge, which stopped manifest generation for every Application (`ComparisonError ... DeadlineExceeded`, repo-server logging `dial tcp ...:22: connect: connection timed out`). The URL must be byte-identical in the `argocd-repo-key` secret (`task components:argocd-secrets`), `repoURL` in `cluster/apps/argocd/values.yaml` and each `cluster/groups/*/values.yaml`, or ArgoCD finds no credentials for the Application. ArgoCD's default known_hosts already trusts `[ssh.github.com]:443`. To change the URL, merge first, then run `task components:argocd-secrets` from `main`. If ArgoCD can no longer fetch at all, patch the `argocd` Application's `spec.source.repoURL` and the `cluster` AppProject's `sourceRepos` to the merged value, and the self-app syncs the rest from `main`.

**ArgoCD repo-server needs relaxed probe timeouts** when managing many charts. `helm dependency build` can take 26s+, exceeding the default 1s liveness probe timeout and causing CrashLoopBackOff (exit 137). The wrapper chart overrides `repoServer.livenessProbe.timeoutSeconds` and `periodSeconds`.

**ArgoCD chart v9.x uses `global.domain` for SSO/OIDC.** The Dex issuer URL is derived from `global.domain`, not `configs.cm.url`. Without it, GitHub SSO fails silently with an empty OIDC issuer. The `server.insecure` flag only works under `configs.params`, not `server:`.

**A chart upgrade that drops a webhook fails ArgoCD's sync when cert-manager's cainjector annotates that config.** cainjector server-side-applies `clientConfig.caBundle` into every webhook entry, so it co-owns each entry's `name` key. When the chart stops rendering an entry, ArgoCD's apply removes only its own fields, and the leftover entry (name plus `caBundle`) fails validation with `sideEffects: Required value` / `exactly one of url or service is required`. intel-gpu 0.37.0 hit this when it dropped the DLB/FPGA webhooks. Fix: `kubectl delete` the Validating/MutatingWebhookConfiguration and sync; ArgoCD recreates it and cainjector re-injects the CA.

**CNPG Cluster CRs require `ServerSideDiff=true,IncludeMutationWebhook=true`** on the ArgoCD Application (via `argocd.argoproj.io/compare-options` annotation). The CNPG operator's mutating webhook adds ~40 default fields to Cluster resources. Without `IncludeMutationWebhook=true`, ArgoCD's server-side diff excludes webhook mutations, causing perpetual OutOfSync. Note: `syncOptions` changes on child Applications are ignored by the parent group app (`ignoreDifferences` on `/spec/syncPolicy`), so use the annotation instead.

**CNPG backups use the Barman Cloud Plugin (not deprecated in-tree barmanObjectStore).** Plugin runs as sidecar injected by barman-cloud-plugin chart in cnpg-system. Config lives in ObjectStore CR, referenced by Cluster via `spec.plugins`. Recovery manifests are generated dynamically by `db:restore` via `helm template` + `yq` — no static recovery templates to drift.

**Before clearing the CNPG S3 WAL archive**, verify all instances are healthy (`kubectl get cluster cnpg-cluster -n cnpg-cluster`). A demoted primary with pending WAL uploads will become unrecoverable if the archive is wiped before it finishes archiving. Fix: delete the stuck instance's pod + PVC — the operator creates a replacement via `pg_basebackup` (new serial number, e.g., cnpg-cluster-4).

**CNPG managed roles** (`spec.managed.roles` with `passwordSecret`) continuously reconcile passwords from Kubernetes secrets into PostgreSQL. App secret tasks (`db3000-secrets`, `gitea-secrets`) read passwords from role secrets in cnpg-cluster namespace rather than vars.yaml. These tasks declare `cnpg-role-secrets` as a `dep:` so passwords are guaranteed to exist before being read. After any credential rotation (deleting and recreating a role secret), re-run the downstream secret tasks and restart the affected pods.

**Longhorn's pre-delete hook (`longhorn-uninstall`) is destructive.** If a Longhorn Application is deleted with `resources-finalizer` and `pre-delete-finalizer`, ArgoCD will repeatedly run the uninstall job. Fix by removing finalizers from the Application (`kubectl patch application longhorn -n argocd --type=json -p='[{"op":"remove","path":"/metadata/finalizers"}]'`), then deleting the uninstall job.

**Talos enforces `baseline` PodSecurity by default on all namespaces.** Components needing privileged access (Longhorn, etc.) require a namespace template with `pod-security.kubernetes.io/enforce: privileged` label.

**Recyclarr fails silently in two ways, both exiting 0.** A duplicate instance name across the `radarr:` and `sonarr:` blocks (e.g. both called `main`) makes it discard the *entire* config and log only `Found 0 config files with 0 Radarr and 0 Sonarr instances` — the CronJob looks healthy while doing nothing. A quality profile name that doesn't exist in the target app logs a `[WRN]` and skips those scores. Validate any config change with `recyclarr sync --preview` before merging and read the output: `Processing <service> server <instance>` must appear for both, with no `[WRN]`.

**Pulling a Recyclarr `quality_profiles` entry in by `trash_id` also syncs every custom format that profile scores** — for SQP-1 WEB that is dozens of release-group, HDR and streaming-service formats, not just the ones listed in `custom_formats`. They are scored only on the guide profile (0 elsewhere), so existing profiles are unaffected, but it means the profile's `minFormatScore`/`cutoffFormatScore` are calibrated for that whole set. Do not override them to suit a smaller hand-picked format list — a single release-group tier contributes 1700, so a threshold sized for a few audio formats lets unwanted releases through. Leave the guide's values unless you have re-derived them against the full set, and read the count off a `recyclarr sync --preview` rather than assuming it: the guide is upstream and changes.

**Recyclarr needs its config directory writable** — it stores state, logs and the cloned TRaSH-Guides repo under `RECYCLARR_CONFIG_DIR`. Mounting the ConfigMap directly at `/config` fails with `Read-only file system: '/config/state'`. Mount an `emptyDir` at `/config` and `subPath` just `recyclarr.yml` into it.

**Plex show sections list shows, not episodes.** `/library/sections/<id>/all` on a `type: show` section returns show objects, which carry no `Media`/`Part` — only episodes do, and they must be requested with `?type=4`. A script that walks `.Media[].Part[]` over the default listing inspects every show, finds nothing, and reports a confident zero. Batch stream detail with `/library/metadata/<id,id,...>` rather than one request per item.

**Plex analyses unanalysed items inside the metadata request.** `/library/metadata/<ids>` runs an on-the-fly Media Analyzer pass on every item Plex considers unanalysed before it responds, at roughly 0.3–0.6s per item, and remembers the result. A Plex upgrade can reset that state library-wide (1.43.4 did): the first `plex-audio-tracks` run afterwards pays for the whole library — a 200-key batch took 122s, and ~2,100 items take 15–20 minutes — while every later run is back to seconds. That is why the script batches 50 keys with a 300s timeout and the Job allows 1800s. A timed-out request isn't wasted: Plex finishes the analysis server-side, so a retry of the same batch returns fast. If a run times out after an upgrade, re-run it rather than shrinking the library it reads.

**The `plex-audio-tracks` CronJob owns Plex's audio track selection** for the token owner's account. It runs nightly and reverts any manual TrueHD re-selection, which is intended for the Plex → Apple TV → Sonos Arc Ultra chain. `task utility:plex-audio-tracks` runs it on demand as a dry run; add `-- --apply` to commit. It refuses plans above `maxChanges` in `values.yaml` so a Plex API change cannot rewrite the library unattended, and `KubeJobFailed` pages on a failed run. When a large plan is genuine (a Plex re-scan that reset selections), raise the cap for one run with `MAX_CHANGES=200 task utility:plex-audio-tracks -- --apply` — the nightly job will otherwise refuse and page every morning until the backlog is cleared. Do not `kubectl set env` the CronJob; ArgoCD self-heal reverts it.

**The same CronJob is the only path from "has TrueHD" to "has a DD+ Atmos file".** After selection it lists every film and episode with TrueHD/DTS:X and no E-AC-3 Atmos track (only a different file gives those height), then moves films tagged `atmos-upgrade` in Radarr onto the `Apple TV Atmos (1080p/2160p)` profile and searches each once. The tag is the opt-in: nothing is moved without it, so tagging a disc remux is the decision to let Radarr replace it with a WEB-DL. The tag is created empty on the first applied run so it is offered in Radarr's UI. The profile name is referenced in both `recyclarr/values.yaml` and `plex-audio-tracks/values.yaml` and must match the live Radarr profile: Recyclarr matches by name, so to rename it change both files and rename the profile in Radarr's UI in the same step, or Recyclarr creates a second profile and leaves the films on the old one. Moves are capped by `radarr.maxMoves` per run (`MAX_MOVES=N task utility:plex-audio-tracks -- --apply` for a bulk tagging session). Episodes are report-only: Sonarr profiles are per-series, so moving a series puts every one of its files up for replacement, not just the listed ones — that is a per-show decision, made by hand. The Sonarr profiles for that are `Apple TV Atmos (2160p)` and `Apple TV Atmos (1080p/2160p)` (TRaSH WEB-2160p Combined: WEB 1080p below WEB 2160p, WEB only, lossless/DTS codecs scored −10000); assign it to a series in Sonarr's UI and search. The Radarr key is read from `recyclarr-api-keys`.

**Allowing 1080p in a Sonarr profile changes *when* Sonarr grabs, not just what.** Sonarr never waits for a better release: it takes the best one available the moment an episode airs, so a profile that permits WEB 1080p grabs a 1080p WEB-DL immediately and downloads the episode again when the 2160p release appears. Quality tier still outranks custom-format score, so the 2160p file always wins in the end and nothing is left downgraded. Put shows that reliably get a 4K release on `Apple TV Atmos (2160p)`; reserve `Apple TV Atmos (1080p/2160p)` for shows where 1080p is the best that will ever exist. Both profiles are WEB-only, so a series whose files are Bluray, HDTV or 720p has *every* file out of profile and churns forever — those belong on the stock `Ultra-HD` / `HD-1080p/UltraHD` / `HD-1080p` / `Any` profiles. Series-to-profile assignment lives in Sonarr's database, not in git, and Sonarr keeps no record of the previous profile, so a mass reassignment cannot be undone automatically.

**A Sonarr/Radarr profile with `min_format_score: 0` will grab releases that match no custom format at all**, which is how two fake torrents (`.exe` and `.zipx` payloads) reached the queue. Sonarr refused to import them and blocklisted them, but the grabs were wasted. The Apple TV profiles set `min_format_score: 1` so a release must match at least one positive format.

**Channel count is not what carries Atmos height.** DD+ Atmos ships as a 5.1 bed plus object metadata (JOC); the Apple TV decodes it and sends Dolby MAT over eARC for the Arc Ultra to render across its 9.1.4 array. A 7.1 E-AC-3 track *without* Atmos has more bed channels and no height, so it is worse on this chain. Rank Atmos above channel count, never the reverse, and do not chase a "DD+ 7.1 Atmos" tier: streaming does not publish one.

**The TV (Samsung UE65KS9500) has no Dolby Vision.** It shows DV only through the HDR10 base layer, which profiles 7, 8 and 10 carry and profile 5 does not. `DV (w/o HDR fallback)` is therefore −10000 on every Sonarr/Radarr profile, and no profile boosts DV or HDR10+. The Apple TV reaches the TV and the Arc Ultra through an OREI BK-401ARC switch (the Arc Ultra is on its eARC input), so the Apple TV sees the switch's EDID, not the TV's. If the Apple TV offers a Dolby Vision output format, the switch is advertising something the TV cannot display.

**File naming lives in the Sonarr/Radarr databases, not git**, because Recyclarr's `media_naming` only accepts TRaSH preset keys and any preset would rename the whole library. The standard formats use `{MediaInfo VideoDynamicRangeType}` (`DV`, `DV HDR10`, `DV HDR10Plus`, `HDR10`, `HDR10Plus`, `HLG`, `PQ`), which is read from the file's DV configuration record. Custom formats match existing files against both the scene name and the filename, so this token is what lets `DV (w/o HDR fallback)` see a profile 5 file on disk: it is named plain `DV` with no `HDR`. With `{MediaInfo VideoDynamicRange}` every HDR file is named `HDR`, and profile 5 files score as ordinary HDR and are never replaced. Keep the token if the format is edited.

**HEVC is already universal at 2160p**, so a codec preference there changes nothing; it only bites at 1080p. TRaSH rejects 1080p x265 at -10000 via `x265 (no HDR/DV)` because those releases are re-encodes of the x264 source, and that rejection is deliberately neutralised to 0 here in favour of the size saving. Overriding one format out of a guide profile logs `has conflicting scores ... (first value wins)` at INFO: that is expected, and Recyclarr resolves it in favour of the explicit `custom_formats` score, but confirm the live score after a sync rather than trusting declaration order. `x265` scores +200 and `SDR` -200. The stock profiles carry the `x265` preference too, since that is where nearly all remaining 1080p x264 files live; their `cutoffFormatScore` of 0 means the preference steers new grabs without putting existing files up for replacement, so the saving accrues forward rather than retroactively. AV1 stays at -10000 on purpose: the Apple TV 4K has no AV1 hardware decode, so an AV1 file forces a CPU transcode on the cluster.

**db3000 media apps use subpath routing** at `db3000.xmple.io/<app>`. Plex is the exception (`plex.xmple.io`) because it cannot serve from a subpath.

**Cloudflare Tunnel routes must target the app's Service, never Traefik.** `db3000.xmple.io` is public through the tunnel for Seerr alone; on the LAN the same host carries Radarr, Sonarr and the rest on subpaths, and forwarding the tunnel to Traefik would publish all of them. The tunnel must be **locally-managed** (`cloudflared tunnel create`): one created in the Zero Trust dashboard ignores the ingress rules in git and uses the dashboard's routes, while still connecting and looking healthy. Adding a hostname to `ingress` doesn't create its DNS record — run `cloudflared tunnel route dns Talos <hostname>` as well. Access is optional per route via `access.audTag`; don't put Seerr behind it (Plex/Jellyfin sign-in and the mobile apps break), and remember `git` over HTTPS can't complete an Access login. See `docs/plans/2026-09-11-cloudflare-tunnel-design.md`.

**Gitea chart templates `targetPort` from `gitea.config.server.HTTP_PORT`**, not from `service.http.targetPort`. This value must be explicitly set in the wrapper values or the Service renders with an empty targetPort that fails schema validation.

**Removing a key from `gitea.config` does not remove it from Gitea.** The chart keeps `app.ini` on the PVC (`/data/gitea/conf/app.ini`) and its init container runs `gitea config edit-ini --apply-env`, which adds and updates keys but never deletes them. A renamed or deprecated setting therefore lingers next to its replacement, as `[migrations] ALLOWED_DOMAINS` did after the move to `ALLOWED_HOST_LIST`. To drop one, back up `app.ini`, delete the line in the running container (`kubectl exec -n gitea deploy/gitea -c gitea -- sed -i ...`), then `kubectl rollout restart deploy/gitea -n gitea`.

**Gitea's version is pinned by `image.tag` in `cluster/apps/gitea/values.yaml`, not by the chart.** The chart's `appVersion` trails Gitea releases (chart 12.7.0 still defaults to 1.27.0, while Gitea has moved on to 28.x and dropped the `1.` prefix). The helper appends `-rootless` itself, so the tag is the plain version.

**Always validate charts locally before pushing:** `helm dependency build <chart> && helm lint <chart> && helm template test <chart> | kubeconform -strict -ignore-missing-schemas -summary`

**There is no test suite:** the chart validation above is the check for a change. To check every chart, run it over each one: `for c in cluster/*/*/; do helm dependency build "$c" && helm lint "$c" && helm template test "$c" | kubeconform -strict -ignore-missing-schemas -summary || break; done`. A change under `cluster/lib/` also needs every chart that consumes it validated, as CI does for `cluster/db3000/*`.

**CI gates every PR to `main`** (`.github/workflows/validate.yaml`, on changed files only): `yamllint -c .yamllint.yaml` (excludes `templates/`), `renovate-config-validator renovate.json`, and the Helm validation above. Run the relevant one locally before pushing — e.g. `npx --yes --package renovate -- renovate-config-validator renovate.json` after editing Renovate config.

There is no pre-commit hook; CI is the only gate. CI runs on draft PRs as well, because the workflow triggers on `pull_request` with no draft condition.

**PR labels:** apply at most one, chosen by commit type: `bug` for `fix`, `enhancement` for `feat`, `documentation` for `docs`, and none for `chore`, `refactor` or anything else. Never apply `renovate` (it belongs to Renovate) or the issue-triage labels `duplicate`, `invalid`, `wontfix`, `question`, `good first issue` and `help wanted`.

**Audits have no production telemetry source.** Prometheus, Loki and Grafana are cluster-internal with no MCP or API access, so `/x:audit` works from the code alone.

**Only override upstream defaults when necessary.** Run `helm show values <repo>/<chart> --version <ver>` to check defaults before adding values. Redundant overrides add maintenance burden and can drift from upstream.

**Traefik chart enforces a values schema.** Always run `helm show values traefik/traefik --version <ver>` to verify value paths before adding new configuration. `helm lint` catches schema violations locally.

**Multi-node control plane requires `control_plane_vip`** in `vars.yaml`. This enables Talos's built-in Virtual IP for the Kubernetes API endpoint. Single control plane nodes don't need it — the endpoint falls back to the node's IP.

**Intel I219 NICs drop to 10Mbps when Intel AMT SOL/IDER is enabled.** The e1000e driver logs `Reset blocked by ME` and `PHY reset is blocked due to SOL/IDER session`. Older I217/I218 NICs (e.g., lenovo1's SHARKBAY board at `0000:00:19.0`) handle this gracefully, but I219 NICs (e.g., ThinkCentre M720q at `0000:00:1f.6`) fall back to 10Mbps. Fix by disabling Intel AMT / Serial over LAN in the BIOS (Devices > Network Setup or Security > Intel AMT).

## Secrets (Not in Git)

| Secret | Namespace | Source |
|---|---|---|
| `cloudflare-api-token` | cert-manager | `task components:cert-manager` (from vars.yaml) |
| `longhorn-s3-secret` | longhorn-system | `task components:longhorn-secret` (from vars.yaml) |
| `cloudflared-tunnel-token` | cloudflared | `task components:cloudflared-secret` (from vars.yaml `cloudflare_tunnel_token`) |
| `argocd-repo-key` | argocd | `task components:argocd-secrets` (from local `argocd-repo-key` file) |
| `argocd-dex-github` | argocd | `task components:argocd-secrets` (from vars.yaml `github_oauth_client_id`/`github_oauth_client_secret`) |
| `media-smb-creds` | db3000 | `task components:db3000-secrets` (from vars.yaml) |
| `transmission-vpn-secrets` | db3000 | `task components:db3000-secrets` (from vars.yaml) |
| `transmission-proxy-credentials` | db3000 | `task components:db3000-secrets` (from vars.yaml) |
| `gluetun-auth-secrets` | db3000 | `task components:db3000-secrets` (from vars.yaml) |
| `seerr-db-secrets` | db3000 | `task components:db3000-secrets` (reads password from `jellyseerr-role-password` in cnpg-cluster) |
| `gitea-admin-secret` | gitea | `task components:gitea-secrets` (from vars.yaml) |
| `gitea-config-secrets` | gitea | `task components:gitea-secrets` (reads DB password from `gitea-role-password` in cnpg-cluster) |
| `{role}-role-password` | cnpg-cluster | internal `cnpg-role-secrets` task (auto-generated, runs as dep of db3000-secrets/gitea-secrets/monitoring-secrets/silo-secret) |
| `grafana-db-secrets` | monitoring | `task components:monitoring-secrets` (reads password from `grafana-role-password` in cnpg-cluster) |
| `cnpg-s3-creds` | cnpg-cluster | `task components:cnpg-secrets` (from vars.yaml) |
| `pgadmin-credentials` | cnpg-cluster | `task components:cnpg-secrets` (from vars.yaml) |
| `renovate-token` | renovate | `task components:renovate-secret` (from vars.yaml + `renovate-app-key.pem` file) |
| `runner-token` | gitea-runner | `task components:runner-token` (from vars.yaml `GITEA_RUNNER_TOKEN`) |
| `github-arc-app` | github-arc-runner | `task components:github-runner-secret` (from vars.yaml + `github-app-key.pem` file) |
| `alertmanager-smtp` | monitoring | `task components:monitoring-secrets` (from vars.yaml) |
| `grafana-admin` | monitoring | `task components:monitoring-secrets` (from vars.yaml) |
| `recyclarr-api-keys` | db3000 | `task components:recyclarr-secret` (reads API keys from the running Radarr/Sonarr pods) |
| `plex-token` | db3000 | `task components:plex-secret` (reads `PlexOnlineToken` from the running Plex pod) |
| `silo-secrets` | db3000 | `task components:silo-secret` (CNPG password from `silo-role-password`; `SECRET_KEY` generated once; S3 keys from vars.yaml, copied into Silo's `server_settings`) |

Generate the deploy key with `ssh-keygen -t ed25519 -f argocd-repo-key -N ""` and add the public key as a read-only deploy key in GitHub repo settings.
