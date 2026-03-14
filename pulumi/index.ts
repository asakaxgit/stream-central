import * as pulumi     from "@pulumi/pulumi";
import * as linode     from "@pulumi/linode";
import * as k8s        from "@pulumi/kubernetes";

// ─────────────────────────────────────────────────────────────────────────────
// Configuration
// All keys have defaults in Pulumi.yaml; override per-stack with:
//   pulumi config set <key> <value>
// ─────────────────────────────────────────────────────────────────────────────
const cfg = new pulumi.Config();

const region               = cfg.get("region")               ?? "us-southeast";
const k8sVersion = cfg.get("k8sVersion") ?? (() => { throw new Error("k8sVersion is required"); })();
const nodeType             = cfg.get("nodeType")             ?? "g6-standard-4";
const nodeCount            = cfg.getNumber("nodeCount")       ?? 3;
const installArgoCD        = cfg.getBoolean("installArgoCD")        ?? true;
const installMetricsServer = cfg.getBoolean("installMetricsServer") ?? true;
const installDopplerOp     = cfg.getBoolean("installDopplerOp")     ?? true;
const argoCDVersion        = cfg.get("argoCDVersion")        ?? "7.7.3";
const metricsServerVersion = cfg.get("metricsServerVersion") ?? "3.12.1";
const gitopsRepo           = cfg.get("gitopsRepo")           ?? "https://github.com/asakaxgit/stream-central";
const gitopsBranch         = cfg.get("gitopsBranch")         ?? "main";
const gitopsPath           = cfg.get("gitopsPath")           ?? "gitops/overlays/linode-prod";

// ── Dex / SSO (optional) ──────────────────────────────────────────────────
// Dex is bundled with Argo CD — no extra install needed.
// Supports GitHub, Google, LDAP, SAML, OIDC connectors.
//
// To enable, set these config keys before `pulumi up`:
//   pulumi config set dexGithubClientId     <client-id>
//   pulumi config set --secret dexGithubClientSecret <client-secret>
//   pulumi config set dexGithubOrg          asakaxgit
//   pulumi config set argoCDHost            argocd.your-domain.com
//
// GitHub OAuth App callback URL must be:
//   https://<argoCDHost>/api/dex/callback
//
const enableDex            = cfg.getBoolean("enableDex")            ?? false;
const argoCDHost           = cfg.get("argoCDHost")                  ?? "";
const dexGithubClientId    = cfg.get("dexGithubClientId")           ?? "";
const dexGithubClientSecret = enableDex
    ? cfg.requireSecret("dexGithubClientSecret")
    : pulumi.output("");
const dexGithubOrg         = cfg.get("dexGithubOrg")               ?? "asakaxgit";
// GitHub team within the org that gets admin role in Argo CD.
// Set to "*" to grant admin to all org members.
const dexAdminTeam         = cfg.get("dexAdminTeam")               ?? "devops";

// Use LINODE_TOKEN from env (e.g. from doppler run) when set; otherwise default provider uses linode:token from Pulumi config.
// Trim to avoid 401 when Doppler/env injects trailing newline.
const linodeTokenEnv = process.env.LINODE_TOKEN;
const linodeProvider = linodeTokenEnv
    ? new linode.Provider("linode-env", { token: linodeTokenEnv.trim() })
    : undefined;

// ─────────────────────────────────────────────────────────────────────────────
// 1. LKE Cluster
// ─────────────────────────────────────────────────────────────────────────────
const cluster = new linode.LkeCluster("ams-lke-cluster", {
    label:      "ams-lke-cluster",
    region,
    k8sVersion,

    pools: [{
        type:  nodeType,
        count: nodeCount,

        // Cluster autoscaler — remove this block if you prefer manual scaling.
        // Autoscaler requires the node count above to sit inside [min, max].
        autoscaler: {
            min: 2,
            max: 6,
        },
    }],

    tags: ["antmedia"],

    controlPlane: {
        // Set to true for production workloads (redundant control plane, extra cost).
        highAvailability: false,
    },
}, linodeProvider ? { provider: linodeProvider } : undefined);

// Linode returns kubeconfig as a base64-encoded string.
// Decode it so the Kubernetes provider can consume it directly.
const kubeconfig = cluster.kubeconfig.apply(kc =>
    Buffer.from(kc, "base64").toString("utf-8"),
);

// ── Outputs ──────────────────────────────────────────────────────────────────
export const clusterId    = cluster.id;
export const clusterLabel = cluster.label;

// Mark as secret so Pulumi encrypts it in state and masks it in CI logs.
export const kubeconfigOutput = pulumi.secret(kubeconfig);

// ─────────────────────────────────────────────────────────────────────────────
// 2. Kubernetes Provider
// ─────────────────────────────────────────────────────────────────────────────
const k8sProvider = new k8s.Provider("lke-k8s", {
    kubeconfig,
    // Server-side apply avoids "field manager" conflicts with Argo CD.
    enableServerSideApply: true,
});

// ─────────────────────────────────────────────────────────────────────────────
// 3. Doppler Kubernetes Operator
// Syncs Doppler secrets → Kubernetes Secrets automatically.
// Replaces the placeholder antmedia-secret and mongodb-auth with real values
// pulled live from Doppler project: saks-media-server.
//
// After install, create a DopplerSecret CR in the antmedia namespace
// (see gitops/base/antmedia/doppler-secret.yaml) referencing a Doppler
// Service Token stored in a bootstrap K8s Secret.
//
// Doppler secret names expected in project saks-media-server:
//   AMS_LICENSE_KEY    — Ant Media Enterprise license key
//   AMS_MONGO_URI      — mongodb://user:pass@mongo.antmedia.svc.cluster.local:27017/antmedia
//   MONGO_USERNAME     — MongoDB username (default: antmedia)
//   MONGO_PASSWORD     — MongoDB password
//   AMS_TURN_SECRET    — TURN shared secret (optional)
// ─────────────────────────────────────────────────────────────────────────────
if (installDopplerOp) {
    const dopplerNs = new k8s.core.v1.Namespace(
        "doppler-operator-ns",
        { metadata: { name: "doppler-operator-system" } },
        { provider: k8sProvider },
    );
    new k8s.helm.v3.Release("doppler-operator", {
        chart:   "doppler-kubernetes-operator",
        version: "1.7.1",
        repositoryOpts: {
            repo: "https://helm.doppler.com",
        },
        namespace:       dopplerNs.metadata.name,
        createNamespace: false,
    }, { provider: k8sProvider, dependsOn: [dopplerNs] });
}

// ─────────────────────────────────────────────────────────────────────────────
// 4. Metrics Server  (required for HPA — antmedia-hpa.yaml targets CPU/memory)
// ─────────────────────────────────────────────────────────────────────────────
if (installMetricsServer) {
    new k8s.helm.v3.Release("metrics-server", {
        chart:   "metrics-server",
        version: metricsServerVersion,
        repositoryOpts: {
            repo: "https://kubernetes-sigs.github.io/metrics-server/",
        },
        namespace: "kube-system",
        values: {
            // --kubelet-insecure-tls is required on LKE because the kubelets
            // use self-signed certificates that the metrics-server cannot verify.
            args: ["--kubelet-insecure-tls"],
        },
    }, { provider: k8sProvider });
}

// ─────────────────────────────────────────────────────────────────────────────
// 4. Argo CD
// ─────────────────────────────────────────────────────────────────────────────
if (installArgoCD) {
    // 4a. Namespace
    const argoCDNs = new k8s.core.v1.Namespace("argocd-ns", {
        metadata: { name: "argocd" },
    }, { provider: k8sProvider });

    // 4b. Argo CD Helm release
    //
    // Dex config is built as a Pulumi Output so the GitHub client secret
    // (which is a secret Output) can be interpolated safely without ever
    // appearing in plain text in the state file.
    const argoCDValues = dexGithubClientSecret.apply(secret => {
        // ── Base values (always applied) ─────────────────────────────────
        const base: Record<string, unknown> = {
            configs: {
                params: {
                    // Run the API server without TLS; terminate TLS at the
                    // ingress or NodeBalancer layer instead.
                    "server.insecure": true,
                },
                cm: {
                    // Public-facing URL — required by Dex for OAuth callbacks.
                    // Safe to set even when Dex is disabled.
                    url: argoCDHost ? `https://${argoCDHost}` : "",
                },
                // ── RBAC policy ───────────────────────────────────────────
                // Default: all authenticated users get read-only access.
                // Members of <dexGithubOrg>:<dexAdminTeam> get full admin.
                // Adjust roles here; full policy reference:
                //   https://argo-cd.readthedocs.io/en/stable/operator-manual/rbac/
                rbac: {
                    "policy.default": "role:readonly",
                    "policy.csv": [
                        `g, ${dexGithubOrg}:${dexAdminTeam}, role:admin`,
                    ].join("\n"),
                },
            },
            server: {
                service: {
                    // ClusterIP — access via `kubectl port-forward` or an Ingress.
                    // Change to "LoadBalancer" to expose directly (costs a NodeBalancer).
                    type: "ClusterIP",
                },
            },
        };

        // ── Dex / SSO (optional) ─────────────────────────────────────────
        // Only added when enableDex = true and credentials are configured.
        // Dex connector type: github — authenticates via GitHub OAuth App.
        // Other connectors (Google, LDAP, SAML) follow the same pattern;
        // replace the connector block below with the appropriate config.
        if (enableDex && dexGithubClientId && secret) {
            (base.configs as Record<string, unknown>)["cm"] = {
                ...((base.configs as Record<string, unknown>)["cm"] as object),
                "dex.config": [
                    `connectors:`,
                    `  - type: github`,
                    `    id: github`,
                    `    name: GitHub`,
                    `    config:`,
                    `      clientID: "${dexGithubClientId}"`,
                    `      clientSecret: "${secret}"`,
                    `      orgs:`,
                    `        - name: "${dexGithubOrg}"`,
                    `          teams:`,
                    `            - "${dexAdminTeam}"`,
                    // loadAllGroups: true — load all org teams as groups.
                    // Lets you map any team without listing them individually above.
                    `      loadAllGroups: true`,
                ].join("\n"),
            };
        }

        return base;
    });

    const argoCD = new k8s.helm.v3.Release("argocd", {
        chart:   "argo-cd",
        version: argoCDVersion,
        repositoryOpts: {
            repo: "https://argoproj.github.io/argo-helm",
        },
        namespace: "argocd",
        values:    argoCDValues,
    }, {
        provider:   k8sProvider,
        dependsOn:  [argoCDNs],
        // Ignore changes that Argo CD mutates at runtime (e.g. ConfigMaps).
        ignoreChanges: ["checksum"],
    });

    // 4c. Bootstrap the Ant Media Server Application
    //
    // This tells Argo CD to watch the GitOps repo and sync the cluster.
    // Equivalent to applying gitops/argocd/antmedia-app.yaml manually, but
    // done here so a single `pulumi up` wires everything together.
    //
    // NOTE: Argo CD CRDs must exist before this resource is created.
    //       The `dependsOn: [argoCD]` ensures the Helm release (which installs
    //       CRDs) completes first.
    new k8s.apiextensions.CustomResource("antmedia-argo-app", {
        apiVersion: "argoproj.io/v1alpha1",
        kind:       "Application",
        metadata: {
            name:      "antmedia",
            namespace: "argocd",
            // This finalizer makes Argo CD delete managed resources when the
            // Application itself is deleted. Remove it if you prefer orphaning.
            finalizers: ["resources-finalizer.argocd.argoproj.io"],
        },
        spec: {
            project: "default",

            source: {
                repoURL:        gitopsRepo,
                targetRevision: gitopsBranch,
                // Points at the Kustomize overlay for this environment.
                // Change gitopsPath config key to target a different overlay.
                path: gitopsPath,
            },

            destination: {
                server:    "https://kubernetes.default.svc",
                namespace: "antmedia",
            },

            syncPolicy: {
                automated: {
                    // Prune: remove resources deleted from Git.
                    prune: true,
                    // SelfHeal: revert out-of-band cluster changes.
                    selfHeal: true,
                },
                syncOptions: [
                    "CreateNamespace=true",
                    "ServerSideApply=true",
                ],
                retry: {
                    limit: 5,
                    backoff: {
                        duration:    "5s",
                        factor:      2,
                        maxDuration: "3m",
                    },
                },
            },
        },
    }, { provider: k8sProvider, dependsOn: [argoCD] });

    // 4d. DopplerSecret for Argo CD repo credentials (stream-central private repo)
    //
    // Prerequisites (one-time):
    //   1. In Doppler: add secrets "url", "username", "password" in the config used for Argo CD:
    //      url      = https://github.com/asakaxgit/stream-central
    //      username = asakaxgit (or your GitHub username)
    //      password = <GitHub Personal Access Token with repo scope>
    //   2. Create a Doppler Service Token for that project/config, then:
    //      kubectl create secret generic doppler-token-argocd -n argocd --from-literal=serviceToken=dp.st.xxx
    //   3. After the operator syncs, label the secret so Argo CD uses it:
    //      kubectl label secret repo-stream-central -n argocd argocd.argoproj.io/secret-type=repository
    //
    new k8s.apiextensions.CustomResource("argocd-repo-doppler-secret", {
        apiVersion: "secrets.doppler.com/v1alpha1",
        kind:       "DopplerSecret",
        metadata: {
            name:      "argocd-repo-stream-central",
            namespace: "argocd",
        },
        spec: {
            tokenSecret: {
                name: "doppler-token-argocd",
            },
            managedSecret: {
                name:      "repo-stream-central",
                namespace: "argocd",
            },
            processors: {
                url:      { type: "plain" },
                username: { type: "plain" },
                password: { type: "plain" },
            },
        },
    }, { provider: k8sProvider, dependsOn: [argoCDNs] });
}
