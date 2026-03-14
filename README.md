# Ant Media Server on Linode Kubernetes Engine

Pulumi + GitOps setup that provisions an LKE cluster, bootstraps Argo CD, and deploys Ant Media Server Enterprise with a full suite of synthetic test streams.

---

## Table of Contents

1. [Architecture](#architecture)
2. [Repository Layout](#repository-layout)
3. [Prerequisites](#prerequisites)
4. [Quick Start](#quick-start)
5. [Pulumi Reference](#pulumi-reference)
6. [GitOps Structure](#gitops-structure)
7. [Test Streaming Sources](#test-streaming-sources)
8. [Local Scripts](#local-scripts)
9. [AMS Port Reference](#ams-port-reference)
10. [Secrets Management](#secrets-management)
11. [Day-2 Operations](#day-2-operations)

---

## Architecture

```
┌─────────────────────────────────────────────────────────────────────┐
│  Your Laptop                                                        │
│  pulumi up  ──────────────────────────────────────────────────┐    │
│  stream-*.sh / register_stream_source.ts                      │    │
└───────────────────────────────────────────────────────────────┼────┘
                                                                │
                                                                ▼
┌─────────────────────────────────────────── Linode LKE ────────────┐
│                                                                    │
│  ┌─────────────┐   GitOps sync   ┌──────────────────────────────┐ │
│  │  Argo CD    │◄────────────────│  GitHub: stream-central     │ │
│  │  (argocd ns)│                 │  overlays/linode-prod        │ │
│  └──────┬──────┘                 └──────────────────────────────┘ │
│         │ deploys                                                  │
│         ▼                                                          │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │  namespace: antmedia                                         │ │
│  │                                                              │ │
│  │  MongoDB (Deployment + PVC)                                  │ │
│  │  Ant Media Server (Deployment + HPA + Service + Ingress)     │ │
│  │                                                              │ │
│  │  ── test-streamer component (dev only) ──────────────────── │ │
│  │  │                                                           │ │
│  │  │  test-streamer Deployment (4 containers)                 │ │
│  │  │  ├── bars-720p    ──RTMP──►  AMS :1935                   │ │
│  │  │  ├── motion-1080p ──RTMP──►  AMS :1935                   │ │
│  │  │  ├── low-360p     ──RTMP──►  AMS :1935                   │ │
│  │  │  └── ts-udp-720p  ──UDP───►  AMS :4950                   │ │
│  │  │                                                           │ │
│  │  │  test-source Deployment (FFmpeg tee → 3 outputs)         │ │
│  │  │  ├── HLS   (MPEG-TS, 2s)    → nginx → AMS pull           │ │
│  │  │  ├── LLHLS (fMP4, 1s/300ms) → nginx → AMS pull           │ │
│  │  │  └── UDP TS push            ──UDP───► AMS :4950           │ │
│  │  └─────────────────────────────────────────────────────────  │ │
│  └──────────────────────────────────────────────────────────────┘ │
│                                                                    │
│  Metrics Server (kube-system) — required for HPA                  │
└────────────────────────────────────────────────────────────────────┘
                          │
             HLS / DASH / WebRTC / RTMP pull
                          │
                       Viewers
```

---

## Repository Layout

```
.
├── pulumi/                          # Infrastructure (Pulumi TypeScript)
│   ├── Pulumi.yaml                  # Stack config + defaults
│   ├── index.ts                     # LKE cluster → Metrics Server → Argo CD
│   ├── package.json
│   └── tsconfig.json
│
├── gitops/                          # Kubernetes manifests (GitOps source of truth)
│   ├── base/
│   │   ├── namespace.yaml
│   │   ├── kustomization.yaml
│   │   ├── mongodb/
│   │   │   ├── kustomization.yaml   # remote upstream URL + patches
│   │   │   ├── mongodb-auth-secret.yaml
│   │   │   ├── mongodb-patch.yaml   # adds auth, resources, PVC mount
│   │   │   └── mongodb-pvc.yaml
│   │   └── antmedia/
│   │       ├── antmedia-deployment.yaml
│   │       ├── antmedia-service.yaml
│   │       ├── antmedia-ingress.yaml
│   │       ├── antmedia-hpa.yaml
│   │       ├── antmedia-secret.yaml
│   │       └── kustomization.yaml
│   │
│   ├── components/
│   │   └── test-streamer/           # optional component (dev only)
│   │       ├── kustomization.yaml
│   │       ├── configmap.yaml       # all endpoint URLs and stream IDs
│   │       ├── deployment.yaml      # RTMP + UDP push containers
│   │       ├── job.yaml             # one-shot smoke-test stream
│   │       ├── test-source.yaml     # tee muxer: HLS + LL-HLS + UDP
│   │       └── hls-register-job.yaml # registers HLS + LL-HLS with AMS REST API
│   │
│   ├── overlays/
│   │   ├── linode-dev/              # dev: smaller sizing + test-streamer component
│   │   └── linode-prod/             # prod: production sizing, pinned image tag
│   │
│   └── argocd/
│       └── antmedia-app.yaml        # standalone Argo CD Application manifest
│
└── scripts/                         # local tooling (run from laptop)
    ├── stream-rtmp.sh               # push RTMP test stream
    ├── stream-srt.sh                # push SRT test stream
    ├── stream-ts.sh                 # push MPEG-TS over UDP or TCP
    ├── verify-streams.sh            # poll AMS REST API + probe HLS manifests
    └── register_stream_source.ts    # register any HLS/RTMP/SRT URL as AMS streamSource
```

---

## Prerequisites

| Tool | Version | Purpose |
|---|---|---|
| Node.js | 18+ | Pulumi runtime, `npx tsx` for scripts |
| Pulumi CLI | 3.x | `pulumi up` |
| kubectl | 1.28+ | cluster access |
| ffmpeg | 6.x | local test scripts |
| jq | any | `verify-streams.sh` |
| linode-cli | optional | inspect regions, instance types, k8s versions |

Install on macOS:
```bash
brew install pulumi kubectl ffmpeg jq
```

---

## Quick Start

### 1. Provision the cluster

```bash
cd pulumi
npm install

# Set required secrets / config
pulumi config set linode:token  YOUR_LINODE_API_TOKEN --secret
# gitopsRepo defaults to https://github.com/asakaxgit/stream-central

# Optional overrides (see Pulumi.yaml for all defaults)
pulumi config set region        us-southeast
pulumi config set nodeType      g6-standard-4
pulumi config set nodeCount     3

pulumi up
```

Pulumi creates:
- LKE cluster with autoscaler (min 2 / max 6 nodes)
- Metrics Server in `kube-system`
- Argo CD in `argocd` namespace
- Argo CD `Application` pointing at `gitops/overlays/linode-prod` in stream-central

```bash
# Save kubeconfig
pulumi stack output kubeconfigOutput --show-secrets > ~/.kube/ams-lke.yaml
export KUBECONFIG=~/.kube/ams-lke.yaml
```

### 2. Push to stream-central and configure Argo CD + Doppler

This repo is intended to live at **https://github.com/asakaxgit/stream-central**. Push the full project (including `gitops/`, `pulumi/`, `scripts/`) to that repo.

**Argo CD needs credentials to clone the private repo.** Use Doppler so the token stays out of Git:

1. **In Doppler** (project used for Argo CD): add secrets  
   `url` = `https://github.com/asakaxgit/stream-central`,  
   `username` = your GitHub username,  
   `password` = a GitHub Personal Access Token (repo scope).

2. **Create a Doppler Service Token** for that project/config, then in the cluster:
   ```bash
   kubectl create secret generic doppler-token-argocd -n argocd --from-literal=serviceToken=dp.st.xxx
   ```

3. **Label the synced secret** (after the Doppler operator has created `repo-stream-central`, ~1 min):
   ```bash
   kubectl label secret repo-stream-central -n argocd argocd.argoproj.io/secret-type=repository
   ```

Argo CD will then use the secret and sync `gitops/overlays/linode-prod` within ~60 seconds.

### 3. Fill in secrets before first sync

Replace placeholder base64 values in these files **before** pushing to Git (or use SOPS/Sealed Secrets):

| File | Keys to replace |
|---|---|
| `base/mongodb/mongodb-auth-secret.yaml` | `username`, `password`, `mongo-uri` |
| `base/antmedia/antmedia-secret.yaml` | `license-key`, `mongo-uri` |

```bash
# Encode a value
echo -n 'yourpassword' | base64
```

### 4. Verify

```bash
# Check Argo CD
kubectl get applications -n argocd

# Check AMS pods
kubectl get pods -n antmedia

# Port-forward and check streams
kubectl port-forward -n antmedia svc/antmedia 5080:5080
./scripts/verify-streams.sh localhost
```

---

## Pulumi Reference

All config keys have defaults in `pulumi/Pulumi.yaml`.

| Key | Default | Description |
|---|---|---|
| `region` | `us-southeast` | Linode region slug |
| `k8sVersion` | `1.31` | LKE Kubernetes version |
| `nodeType` | `g6-standard-4` | Worker node instance type (4 vCPU / 8 GB) |
| `nodeCount` | `3` | Initial node count |
| `installArgoCD` | `true` | Install Argo CD via Helm |
| `installMetricsServer` | `true` | Install Metrics Server (required for HPA) |
| `argoCDVersion` | `7.7.3` | Argo CD Helm chart version |
| `metricsServerVersion` | `3.12.1` | Metrics Server Helm chart version |
| `gitopsRepo` | `https://github.com/asakaxgit/stream-central` | GitOps repo Argo CD watches |
| `gitopsBranch` | `main` | Branch to track |
| `gitopsPath` | `gitops/overlays/linode-prod` | Kustomize overlay path in repo |

Stack outputs:

| Output | Description |
|---|---|
| `clusterId` | LKE cluster ID |
| `clusterLabel` | LKE cluster label |
| `kubeconfigOutput` | Decoded kubeconfig (secret) |

---

## GitOps Structure

### MongoDB base

The MongoDB base references the official Ant Media Server manifest directly:

```yaml
# gitops/base/mongodb/kustomization.yaml
resources:
  - https://raw.githubusercontent.com/ant-media/Scripts/master/kubernetes/ams-k8s-mongodb.yaml
  - mongodb-pvc.yaml
  - mongodb-auth-secret.yaml
patches:
  - path: mongodb-patch.yaml   # adds auth env, resource limits, PVC mount
```

To vendor the file (recommended for production or air-gapped clusters):
```bash
curl -sL https://raw.githubusercontent.com/ant-media/Scripts/master/kubernetes/ams-k8s-mongodb.yaml \
  -o gitops/base/mongodb/upstream-mongodb.yaml
# then replace the URL with: - upstream-mongodb.yaml
```

### Overlays

| Overlay | Namespace | AMS replicas | HPA | Test streamer | Image tag |
|---|---|---|---|---|---|
| `linode-dev` | `antmedia` | 1 | min 1 / max 2 | ✅ enabled | `2.10.0-dev` |
| `linode-prod` | `antmedia` | 3 | min 3 / max 10 | ❌ not included | `2.10.0` |

Day-to-day changes (image tag bump, replica count, config) are made via **pull request** to this repo. Argo CD applies them automatically within seconds of merge.

### Argo CD Application

The `Application` is created by Pulumi (`index.ts`) on first `pulumi up`. The equivalent standalone manifest is at `gitops/argocd/antmedia-app.yaml` — apply it manually if needed:

```bash
kubectl apply -f gitops/argocd/antmedia-app.yaml
```

---

## Test Streaming Sources

The `components/test-streamer` Kustomize Component is active in `linode-dev` only. It adds four resources to the cluster:

### `deployment.yaml` — always-on push streams (4 containers)

| Container | Content | Resolution | FPS | Bitrate | Protocol | AMS Port | Stream ID |
|---|---|---|---|---|---|---|---|
| `bars-720p` | SMPTE colour bars | 1280×720 | 30 | 2 Mbps | RTMP/FLV | 1935 | `test-bars-720p` |
| `motion-1080p` | Moving testsrc2 | 1920×1080 | 30 | 4 Mbps | RTMP/FLV | 1935 | `test-motion-1080p` |
| `low-360p` | testsrc2 (mobile) | 640×360 | 15 | 400 kbps | RTMP/FLV | 1935 | `test-low-360p` |
| `ts-udp-720p` | SMPTE colour bars | 1280×720 | 30 | 2 Mbps | MPEG-TS/UDP | 4950 | set in AMS admin |

All containers retry automatically on FFmpeg exit.

### `test-source.yaml` — single encode, triple output (tee muxer)

One FFmpeg process encodes once and fans out to three sinks simultaneously:

| Output | Format | Segments | Parts | Path | AMS consumes via |
|---|---|---|---|---|---|
| Standard HLS | MPEG-TS | 2s | — | `/hls/stream.m3u8` | Stream Fetcher pull → `test-hls-pull` |
| **Low-Latency HLS** | **fMP4** | **1s** | **300ms** | `/llhls/stream.m3u8` | Stream Fetcher pull → `test-llhls-pull` |
| MPEG-TS/UDP | MPEG-TS | — | — | `udp://antmedia:4950` | UDP listener |

> **LL-HLS latency:** static nginx serving gives ~1-3s latency. For true sub-second latency, front nginx with a CDN or LL-HLS-aware origin (Fastly, CloudFront, or `nginx-vod-module`) that supports `EXT-X-SERVER-CONTROL: CAN-BLOCK-RELOAD=YES`.

### `job.yaml` — on-demand smoke test

Pushes a 60-second RTMP stream, then exits. Use for CI or manual checks:

```bash
# Trigger a new run
kubectl create job test-stream-$(date +%s) \
  --from=job/test-stream-ondemand -n antmedia
```

### `hls-register-job.yaml` — AMS stream source registration

Registers both HLS pull sources with AMS REST API on startup. Re-trigger after an AMS restart:

```bash
kubectl delete job register-stream-sources -n antmedia
kubectl apply  -f gitops/components/test-streamer/hls-register-job.yaml -n antmedia
```

### All ingestion paths at a glance

| Source | Protocol | Direction | AMS stream ID |
|---|---|---|---|
| `bars-720p` | RTMP | push | `test-bars-720p` |
| `motion-1080p` | RTMP | push | `test-motion-1080p` |
| `low-360p` | RTMP | push | `test-low-360p` |
| `ts-udp-720p` | MPEG-TS/UDP | push | set in AMS admin |
| `test-source` HLS | HLS (HTTP) | AMS pull | `test-hls-pull` |
| `test-source` LLHLS | LL-HLS (HTTP) | AMS pull | `test-llhls-pull` |
| `test-source` UDP | MPEG-TS/UDP | push | set in AMS admin |

### AMS output formats (all ingested streams)

| Format | URL pattern |
|---|---|
| HLS | `http://<host>:5080/LiveApp/streams/<id>.m3u8` |
| DASH | `http://<host>:5080/LiveApp/streams/<id>.mpd` |
| WebRTC | `https://<host>:5443/LiveApp/play.html?id=<id>` |
| RTMP pull | `rtmp://<host>:1935/LiveApp/<id>` |
| LL-HLS | `https://<host>:5443/LiveApp/streams/<id>.m3u8` |

---

## Local Scripts

All scripts require only `ffmpeg` and `jq` (no extra packages).

### `scripts/stream-rtmp.sh` — RTMP push

```bash
./scripts/stream-rtmp.sh <ams-host> [mode] [duration]
# modes: bars | motion | low | file | webcam   default: bars
# duration: seconds, 0=infinite                default: 0

# Examples
./scripts/stream-rtmp.sh 45.79.100.200
./scripts/stream-rtmp.sh 45.79.100.200 motion 120
./scripts/stream-rtmp.sh 45.79.100.200 file /path/to/video.mp4
STREAM_KEY=mykey ./scripts/stream-rtmp.sh 45.79.100.200 bars

# Via port-forward (no NodeBalancer needed)
kubectl port-forward -n antmedia svc/antmedia 1935:1935
./scripts/stream-rtmp.sh localhost bars
```

### `scripts/stream-srt.sh` — SRT push

```bash
./scripts/stream-srt.sh <ams-host> [mode] [duration]
# Requires AMS: Admin → LiveApp → Settings → SRT → Enable (port 4200)
```

### `scripts/stream-ts.sh` — MPEG-TS push (UDP or TCP)

```bash
./scripts/stream-ts.sh <ams-host> [mode] [udp|tcp] [duration]
# Requires AMS: Admin → LiveApp → Settings → TS Ingest → Enable (port 4950)
```

### `scripts/verify-streams.sh` — health check

```bash
./scripts/verify-streams.sh <ams-host> [app]
# Queries AMS REST API, probes HLS manifests, prints viewer URLs
```

### `scripts/register_stream_source.ts` — register any external URL

```bash
# Requires Node 18+ (fetch built-in); tsx auto-fetched via npx
npx tsx scripts/register_stream_source.ts \
    --ams-url    http://45.79.100.200:5080 \
    --stream-url http://example.com/live/stream.m3u8 \
    --stream-id  my-source \
    --name       "My Source"

# Delete
npx tsx scripts/register_stream_source.ts \
    --ams-url   http://45.79.100.200:5080 \
    --stream-id my-source \
    --delete

# Environment variables also work
AMS_URL=http://localhost:5080 STREAM_URL=http://... npx tsx scripts/register_stream_source.ts
```

---

## AMS Port Reference

| Port | Protocol | Purpose | Exposed in |
|---|---|---|---|
| 5080 | TCP | HTTP: management UI, HLS, DASH, REST API | `antmedia-service.yaml` LoadBalancer |
| 5443 | TCP | HTTPS: WebRTC signaling, secure HLS, LL-HLS | `antmedia-service.yaml` LoadBalancer |
| 1935 | TCP | RTMP ingestion + RTMP pull | `antmedia-service.yaml` LoadBalancer |
| 4200 | TCP+UDP | SRT ingestion | uncomment in `antmedia-service.yaml` |
| 4950 | UDP | MPEG-TS/UDP ingestion | uncomment in `antmedia-service.yaml` |

Enable SRT and UDP TS in `gitops/base/antmedia/antmedia-service.yaml` (commented blocks) and in AMS admin panel.

---

## Secrets Management

Secrets in this repo are **placeholders** — replace before deploying or integrate a secret manager.

| Secret | File | Keys |
|---|---|---|
| MongoDB credentials | `base/mongodb/mongodb-auth-secret.yaml` | `username`, `password`, `mongo-uri` |
| AMS license + Mongo URI | `base/antmedia/antmedia-secret.yaml` | `license-key`, `mongo-uri` |

**Recommended approaches:**

- **SOPS + age** — encrypt secret files in Git; decrypt at apply time
- **Sealed Secrets** — `kubeseal` produces Kubernetes-native encrypted manifests
- **External Secrets Operator** — pull secrets from Linode Secrets Manager, Vault, or AWS SSM at runtime

---

## Day-2 Operations

### Deploy a new AMS image tag

Edit `gitops/overlays/linode-prod/kustomization.yaml`:
```yaml
images:
  - name: antmedia/enterprise
    newTag: "2.11.0"   # ← bump this
```
Open a PR → merge → Argo CD rolls out within seconds.

### Scale manually

```bash
kubectl scale deployment antmedia --replicas=5 -n antmedia
# Note: HPA will override this; adjust HPA bounds instead for permanent change
```

### Access Argo CD UI

```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443
# Open https://localhost:8080
# Default admin password:
kubectl get secret argocd-initial-admin-secret -n argocd \
  -o jsonpath='{.data.password}' | base64 -d
```

### Temporarily enable test-streamer in prod

```bash
# Apply directly (does not go through GitOps)
kubectl apply -k gitops/components/test-streamer -n antmedia
# Remove when done
kubectl delete -k gitops/components/test-streamer -n antmedia
```

### Check stream health

```bash
# Via NodeBalancer IP
./scripts/verify-streams.sh <NodeBalancer-IP>

# Via port-forward
kubectl port-forward -n antmedia svc/antmedia 5080:5080
./scripts/verify-streams.sh localhost
```
