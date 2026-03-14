# CLAUDE.md — Ant Media Server on LKE

This file is the authoritative briefing for Claude Code on this repository.
Read it at the start of every session.

---

## What this repo is

Infrastructure + GitOps configuration to run **Ant Media Server Enterprise (AMS)**
on **Linode Kubernetes Engine (LKE)** with a full test-streaming setup.

- **Pulumi (TypeScript)** provisions the LKE cluster and bootstraps Argo CD.
- **Kustomize** manages all Kubernetes manifests — Argo CD syncs them from Git.
- **OvenPlayer** is the test player (Bitmovin is the eventual production player).

---

## Repository layout

```
antmediaserver/
├── pulumi/                      Pulumi project — infra only
│   ├── index.ts                 LKE cluster + Argo CD + Metrics Server
│   ├── Pulumi.yaml
│   ├── package.json
│   └── tsconfig.json
│
├── gitops/                      Kustomize GitOps tree — Argo CD source of truth
│   ├── base/
│   │   ├── namespace.yaml
│   │   ├── antmedia/            AMS Deployment, Service, Ingress, HPA, Secret
│   │   └── mongodb/             MongoDB StatefulSet, PVC, auth Secret
│   │
│   ├── overlays/
│   │   ├── linode-dev/          Dev: 1 replica, smaller limits, test-streamer + player ON
│   │   └── linode-prod/         Prod: 2+ replicas, tighter config, test tools OFF
│   │
│   ├── components/
│   │   ├── test-streamer/       Synthetic FFmpeg sources (dev-only component)
│   │   └── player/              OvenPlayer test UI (dev-only component)
│   │
│   └── argocd/
│       └── antmedia-app.yaml    Argo CD Application manifest (reference copy)
│
└── scripts/
    └── register_stream_source.ts   CLI: register/delete an HLS pull source in AMS
```

---

## Pulumi (`pulumi/index.ts`)

**What it creates:**
1. LKE cluster (`linode.LkeCluster`) — region, k8s version, node pool all configurable
2. Kubernetes provider using the decoded kubeconfig
3. **Metrics Server** (Helm, `kube-system`) — required for HPA
4. **Argo CD** (Helm, `argocd` namespace) + bootstrap `Application` CR

**Key config keys** (set with `pulumi config set`):

| Key | Default | Notes |
|-----|---------|-------|
| `region` | `us-southeast` | Linode region slug |
| `k8sVersion` | `1.31` | LKE k8s version |
| `nodeType` | `g6-standard-4` | 4 vCPU / 8 GB |
| `nodeCount` | `3` | Starting count; autoscaler range 2–6 |
| `installArgoCD` | `true` | |
| `installMetricsServer` | `true` | |
| `gitopsRepo` | `https://github.com/asakaxgit/stream-central` | Argo CD watches this |
| `gitopsPath` | `gitops/overlays/linode-prod` | Overlay path inside the repo (monorepo) |
| `enableDex` | `false` | Set `true` to enable Dex SSO |
| `argoCDHost` | `""` | Public hostname for Argo CD (needed for OAuth callback) |
| `dexGithubClientId` | `""` | GitHub OAuth App client ID |
| `dexGithubClientSecret` | — | **Secret.** GitHub OAuth App client secret |
| `dexGithubOrg` | `asakaxgit` | GitHub org name |
| `dexAdminTeam` | `devops` | GitHub team that gets Argo CD `role:admin` |

**Outputs:** `clusterId`, `clusterLabel`, `kubeconfigOutput` (secret)

**Never use `pulumi destroy` without confirming** — it deletes the LKE cluster.

---

## GitOps layer

### Kustomize structure rules
- `base/` contains environment-agnostic manifests with sane defaults.
- `overlays/` patch base for specific environments — never duplicate full objects.
- `components/` are opt-in feature sets activated via `components:` in an overlay.
- **Dev overlay** includes both `test-streamer` and `player` components.
- **Prod overlay** does NOT include test tools.

### Namespace
All AMS resources live in the `antmedia` namespace.
Argo CD lives in the `argocd` namespace (managed by Pulumi Helm release).

### AMS Deployment (`base/antmedia/antmedia-deployment.yaml`)
- Image: `antmedia/enterprise:latest` (or custom from `ghcr.io/asakaxgit/...`)
- `MODE=cluster` — requires MongoDB for shared state
- `PUBLIC_IP` env var must be set (overlay patch) to the LoadBalancer external IP for WebRTC ICE candidates
- HostNetwork mode is commented out — uncomment for WebRTC without TURN
- `terminationGracePeriodSeconds: 60` — allows streams to drain on rolling update
- `maxUnavailable: 0` — never drop live streams during rollout

### AMS Service (`base/antmedia/antmedia-service.yaml`)
- TCP LoadBalancer: ports 5080 (HTTP), 5443 (HTTPS/WSS), 1935 (RTMP)
- UDP WebRTC service is commented out — enable it or use HostNetwork / TURN

### HPA (`base/antmedia/antmedia-hpa.yaml`)
- Scale out at 60% CPU or 70% memory
- Scale up fast (2 pods / 60s), scale down slow (1 pod / 120s, 5 min window)
- Dev overlay patches: min=1, max=2. Prod base: min=2, max=6.

### Secrets (`base/antmedia/antmedia-secret.yaml`, `base/mongodb/mongodb-auth-secret.yaml`)
- Placeholders with base64 `changeme` values
- Replace with SOPS / SealedSecrets before any real deployment
- Keys: `mongo-uri`, `license-key`, `turn-secret` (optional)

---

## Test streaming (`components/test-streamer/`)

### Stream sources — full table

| Stream ID | Container | Ingest Protocol | Content | Resolution | Bitrate |
|-----------|-----------|-----------------|---------|------------|---------|
| `test-bars-720p` | `bars-720p` | RTMP push | SMPTE HD colour bars + 1 kHz | 1280×720 | 2 Mbps |
| `test-motion-1080p` | `motion-1080p` | RTMP push | testsrc2 moving pattern | 1920×1080 | 4 Mbps |
| `test-low-360p` | `low-360p` | RTMP push | testsrc2 mobile sim | 640×360 | 400 kbps |
| `test-ts-udp` | `ts-udp-720p` | MPEG-TS / UDP | SMPTE bars + 500 Hz | 1280×720 | 2 Mbps |
| `test-hls-pull` | `test-source` (ffmpeg tee) | HLS pull | SMPTE bars — MPEG-TS segs, 2 s | 1280×720 | 2 Mbps |
| `test-llhls-pull` | `test-source` (ffmpeg tee) | LL-HLS pull | SMPTE bars — fMP4, 1 s / 300 ms parts | 1280×720 | 2 Mbps |

### Files
- `deployment.yaml` — always-on Deployment; 4 containers (bars, motion, low, ts-udp)
- `test-source.yaml` — `test-source` Deployment: FFmpeg **tee muxer** → 3 simultaneous outputs:
  - `/data/hls/stream.m3u8` (MPEG-TS, 2 s segments)
  - `/data/llhls/stream.m3u8` (fMP4, 1 s segments, 300 ms parts — LL-HLS)
  - `udp://antmedia:4950` (MPEG-TS UDP push)
  - nginx sidecar serves both HLS paths on port 80
  - `Service: test-service` (ClusterIP)
- `configmap.yaml` — `test-streamer-config` ConfigMap; all URLs and stream IDs
- `job.yaml` — one-shot RTMP smoke-test Job
- `hls-register-job.yaml` — calls AMS REST API to register HLS/LL-HLS pull sources

### LL-HLS notes
- Requires fMP4 segments (not MPEG-TS)
- GOP must be ≤ segment duration (1 s at 30 fps = 30 frames → `-g 30`)
- Static nginx gives ~1–3 s latency; true sub-second requires CAN-BLOCK-RELOAD support
  (Fastly, CloudFront, nginx-vod-module, or an LL-HLS-aware origin)
- AMS can **output** LL-HLS natively to viewers from any ingested stream

### UDP TS
- AMS Enterprise must have UDP receive port enabled in admin panel (default 4950)
- Port must also be exposed in `antmedia-service.yaml` as a UDP port
- `pkt_size=1316` = 7 × 188-byte TS packets per UDP frame

---

## OvenPlayer test UI (`components/player/`)

- `index.html` — standalone HTML file; edit directly, no build step
- `kustomization.yaml` uses `configMapGenerator` to wrap `index.html` into a ConfigMap
  with `disableNameSuffixHash: true` so the volume mount name stays stable
- `deployment.yaml` — nginx 1.27-alpine serving the HTML + LoadBalancer Service port 80

**URL params:**
```
http://<player-lb-ip>/?host=<ams-ip>&app=LiveApp&stream=test-bars-720p&proto=auto
```

**Proto values:** `auto` (WebRTC → LL-HLS → HLS → DASH) | `webrtc` | `llhls` | `hls` | `dash`

**WebRTC note:** OvenPlayer's `webrtc` type uses OvenMediaEngine's signaling.
AMS 2.6+ supports WHEP; if signaling is incompatible it falls back gracefully to HLS.

**Planned:** swap OvenPlayer for Bitmovin Player when a license is available.

---

## `scripts/register_stream_source.ts`

Registers or deletes an external HLS/RTMP/SRT URL as an AMS Stream Source via REST API.
No extra npm packages — uses Node 18 built-in `fetch`.

```bash
# Register
npx tsx scripts/register_stream_source.ts \
  --ams-url http://<AMS_IP>:5080 \
  --stream-url http://example.com/live/stream.m3u8 \
  --stream-id my-source

# Delete
npx tsx scripts/register_stream_source.ts \
  --ams-url http://<AMS_IP>:5080 \
  --stream-id my-source \
  --delete
```

---

## Argo CD

- Installed by Pulumi into the `argocd` namespace
- API server runs insecure (no TLS) — terminate TLS at ingress/NodeBalancer
- Argo CD `Application` CR is bootstrapped by Pulumi pointing at `gitopsRepo`/`gitopsPath`
- `gitops/argocd/antmedia-app.yaml` is a reference copy of the Application manifest
- `selfHeal: true` + `prune: true` — Argo CD keeps cluster = Git, reverts manual changes

**Access Argo CD UI:**
```bash
kubectl port-forward svc/argocd-server -n argocd 8080:80
# → http://localhost:8080  (admin / get password below)
kubectl get secret argocd-initial-admin-secret -n argocd \
  -o jsonpath='{.data.password}' | base64 -d
```

---

## Day-to-day workflows

### Bootstrap a new cluster
```bash
cd pulumi
pulumi config set gitopsRepo https://github.com/asakaxgit/stream-central  # default
pulumi config set linode:token <TOKEN> --secret
pulumi up
```

### Deploy / update AMS config
```bash
# Edit a manifest, then:
git add . && git commit -m "..." && git push
# Argo CD auto-syncs within ~3 minutes (polling interval)
```

### Instant sync (no wait)
```bash
argocd app sync antmedia
# or via kubectl:
kubectl annotate app antmedia -n argocd argocd.argoproj.io/refresh=hard
```

### Apply dev overlay manually (bypass Argo CD)
```bash
kustomize build gitops/overlays/linode-dev | kubectl apply -f -
# or:
kubectl apply -k gitops/overlays/linode-dev
```

### Get AMS external IP
```bash
kubectl get svc antmedia -n antmedia
```

### Get OvenPlayer URL
```bash
kubectl get svc oven-player -n antmedia
# → http://<EXTERNAL-IP>/?host=<AMS-IP>&stream=test-bars-720p
```

### Watch stream registration job
```bash
kubectl logs -n antmedia -l job-name=register-hls-source -f
```

---

## Constraints and conventions

- **Secrets are placeholders** — use SOPS or SealedSecrets before real deployment.
  Never commit real values to Git.
- **Kustomize only** for K8s manifests — no raw `kubectl apply` of ad-hoc YAML.
- **Pulumi manages infra** (cluster, Argo CD, Metrics Server).
  **Argo CD manages apps** (AMS, MongoDB, test tools). Never cross the boundary.
- **`disableNameSuffixHash: true`** is required on all `configMapGenerator` entries
  that are referenced by name in `volumeMounts` or `env`. Without it Kustomize
  appends a content hash that breaks the reference.
- **`enableServerSideApply: true`** on the Pulumi k8s Provider prevents field-manager
  conflicts between Pulumi and Argo CD when both touch the same resource.
- **LL-HLS needs fMP4** — never use `hls_segment_type=mpegts` for LL-HLS output.
  The tee muxer in `test-source.yaml` keeps them separate intentionally.
- **WebRTC UDP port ranges** cannot be expressed in a Kubernetes Service. Options:
  HostNetwork mode, a TURN server (coturn), or a single UDP NodeBalancer port.
- AMS **`maxUnavailable: 0`** must not be changed — setting it to 1 will drop
  live streams during rolling updates.
