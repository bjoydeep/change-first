# Deploying pr-analyzer with OpenShell on OCP

OpenShell is a secure agent runtime that runs on top of the
[kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) CRD.
It replaces the plain `Deployment` with an isolated, policy-governed sandbox workload.

> **Kata Containers / gVisor are not required.** These secure `RuntimeClass` options add
> kernel-level VM isolation for running untrusted third-party code. For `pr-analyzer` (a
> trusted, first-party image), the default containerd runtime on OCP is sufficient. You still
> get NetworkPolicy isolation via OVN-Kubernetes and OpenShell's policy gateway without them.

## What changes vs the current deployment

| Resource | Current | OpenShell |
|---|---|---|
| `namespace.yaml` | `change-first` | `openshell` (gateway + workload land here) |
| `deployment.yaml` | `Deployment` | Dropped — OpenShell manages the workload pod |
| `service.yaml` | ClusterIP Service | Dropped — OpenShell gateway has its own Service |
| `route.yaml` | OCP Route → pr-analyzer Service | OCP Route → OpenShell gateway Service |
| `configmap.yaml` | namespace: change-first | Re-apply to namespace: openshell |
| `secret.yaml` | namespace: change-first | Re-apply to namespace: openshell |
| `rbac.yaml` | ServiceAccount in change-first | ServiceAccount in openshell (subjects updated) |
| `managedserviceaccount.yaml` | unchanged | unchanged |

## Prerequisites

- OCP with Kubernetes ≥ 1.33 (confirmed: v1.36.5 on this cluster)
- `helm` ≥ 3.x (confirmed: v4.1.0)
- `oc` logged in as cluster-admin
- Image `quay.io/bjoydeep/pr-analyzer:latest` is public — no pull secret needed

---

## Step 1 — Install the Agent Sandbox CRD

OpenShell depends on this CRD for all sandbox lifecycle management.

```bash
kubectl apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/v1.0.12/sandbox-with-extensions.yaml
```

Verify:
```bash
kubectl -n agent-sandbox-system get pods
# Expected: controller pod in Running state
```

---

## Step 2 — Discover the latest OpenShell chart version

```bash
helm show chart oci://quay.io/ai-openshell/charts/openshell | grep ^version
```

Use the version printed here in every `helm` command below. At the time of writing this was `0.1.10`.

---

## Step 3 — Create namespace and install OpenShell gateway

The chart defaults (`runAsUser: 1000`, `fsGroup: 1000`) are outside OCP's namespace UID range.
`deploy/values-ocp.yaml` nulls them out so the `restricted-v2` SCC assigns values from the
namespace range automatically. Always pass this file — without it the StatefulSet pod will not start.

```bash
kubectl create namespace openshell

helm upgrade --install openshell \
  oci://quay.io/ai-openshell/charts/openshell \
  --version <version> \
  --namespace openshell \
  --values deploy/values-ocp.yaml
```

Wait for readiness:
```bash
kubectl -n openshell rollout status statefulset/openshell
```

---

## Step 4 — Apply ConfigMap and Secret to the openshell namespace

The workload pod runs in `openshell`, so config and credentials must be there.

```bash
# Edit configmap.yaml — change namespace: change-first → openshell, then apply
oc apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: pr-analyzer-config
  namespace: openshell
  labels:
    app: pr-analyzer
data:
  OPENAI_BASE_URL: "https://api.openai.com/v1"
  MODEL_NAME: "gpt-4o"
  AGENT_MAX_TURNS: "10"
  ENABLED_SKILLS: "all"
  TIER2_ENABLED: "false"
  TIER2_LOG_LEVEL: "debug"
  LOG_LEVEL: "info"
EOF

# Copy your secret.yaml, change namespace to openshell, then apply
cp deploy/secret.template deploy/secret-openshell.yaml
# edit secret-openshell.yaml: set namespace: openshell and fill in real values
oc apply -f deploy/secret-openshell.yaml
```

> `secret-openshell.yaml` is gitignored the same as `secret.yaml` — never commit it.

---

## Step 5 — Apply RBAC with updated namespace

The `ClusterRole pr-analyzer` is cluster-scoped and already exists from `deploy/rbac.yaml` — no
change needed there. Only the ServiceAccount (new namespace) and ClusterRoleBinding subjects
(namespace reference) need updating.

```bash
oc apply -f - <<EOF
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pr-analyzer
  namespace: openshell
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: pr-analyzer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: pr-analyzer
subjects:
  - kind: ServiceAccount
    name: pr-analyzer
    namespace: openshell
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: pr-analyzer-view
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: view
subjects:
  - kind: ServiceAccount
    name: pr-analyzer
    namespace: openshell
EOF
```

The token-reader binding is now a `ClusterRoleBinding` in `deploy/rbac.yaml` — no per-cluster
namespace patching needed. It covers all managed cluster namespaces on the hub automatically,
including any new clusters added later. Apply with the subject namespace overridden to `openshell`:

```bash
oc apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: pr-analyzer-token-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: pr-analyzer-token-reader
subjects:
  - kind: ServiceAccount
    name: pr-analyzer
    namespace: openshell
EOF
```

---

## Step 6 — Deploy pr-analyzer as a Sandbox workload

`pr-analyzer` is a persistent webhook service, not an on-demand agent session. It runs as a
`Sandbox` CRD directly — the OpenShell gateway enforces policy, the agent-sandbox controller
keeps the pod alive as a singleton.

```bash
oc apply -f deploy/sandbox-pr-analyzer.yaml
```

`deploy/sandbox-pr-analyzer.yaml`:

```yaml
apiVersion: agents.x-k8s.io/v1beta1
kind: Sandbox
metadata:
  name: pr-analyzer
  namespace: openshell
spec:
  podTemplate:
    spec:
      serviceAccountName: pr-analyzer
      containers:
        - name: pr-analyzer
          image: quay.io/bjoydeep/pr-analyzer:latest
          ports:
            - containerPort: 8080
          envFrom:
            - secretRef:
                name: pr-analyzer-secret
            - configMapRef:
                name: pr-analyzer-config
          livenessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 10
            periodSeconds: 30
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 10
          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              cpu: 500m
              memory: 512Mi
```

Verify the sandbox is running:
```bash
oc -n openshell get sandboxes
oc -n openshell get pods -l sandbox.sigs.k8s.io/name=pr-analyzer
```

---

## Step 7 — Expose via OCP Route

OpenShell's gateway Service replaces the previous `service.yaml` + `route.yaml`.

```bash
oc -n openshell create route passthrough openshell \
  --service=openshell \
  --port=8080
```

Get the webhook URL:
```bash
echo "https://$(oc -n openshell get route openshell -o jsonpath='{.spec.host}')/webhook"
```

Set this URL in your GitHub repository webhook settings.

---

## Step 8 — Extract mTLS certs and register CLI

```bash
mkdir -p ~/.config/openshell/gateways/k8s/mtls

kubectl -n openshell get secret openshell-client-tls \
  -o jsonpath='{.data.ca\.crt}' | base64 -d > ~/.config/openshell/gateways/k8s/mtls/ca.crt

kubectl -n openshell get secret openshell-client-tls \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > ~/.config/openshell/gateways/k8s/mtls/tls.crt

kubectl -n openshell get secret openshell-client-tls \
  -o jsonpath='{.data.tls\.key}' | base64 -d > ~/.config/openshell/gateways/k8s/mtls/tls.key

openshell gateway add https://$(oc -n openshell get route openshell -o jsonpath='{.spec.host}') \
  --name k8s

openshell status
```

---

## Step 9 — ManagedServiceAccount (unchanged)

`deploy/managedserviceaccount.yaml` does not need changes — it creates SAs on managed clusters
and syncs tokens back to the hub. The token Secrets land in `dsf-mc`, `dsf-mc-02`, and
`subbarao-hub` namespaces on the hub, which the pr-analyzer reads via the token-reader Roles
updated in Step 5.

```bash
oc apply -f deploy/managedserviceaccount.yaml
```

---

## Verify the deployment

```bash
# Gateway running
kubectl -n openshell get pods

# Sandbox workload created
kubectl -n openshell get sandboxes

# Route reachable
curl -k https://$(oc -n openshell get route openshell -o jsonpath='{.spec.host}')/healthz
```

---

## Architecture notes

### The two layers are independent

`agent-sandbox` and OpenShell are separate projects that compose but do not require each other:

```
kubernetes-sigs/agent-sandbox   ← owns the Sandbox CRD (agents.x-k8s.io)
                                  manages pod lifecycle, restart, singleton

OpenShell gateway               ← ALSO creates Sandbox CRDs internally,
                                  but only for sandboxes it spawns via CLI
                                  AND wires up NetworkPolicy enforcement on them
```

`deploy/sandbox-pr-analyzer.yaml` applies the Sandbox CRD **directly**. The agent-sandbox
controller picks it up and runs the pod — OpenShell never touched it, so no
`openshell.ai/managed-by=openshell` label, no NetworkPolicy, no governance. The OpenShell
gateway is running but governs nothing in the current setup.

---

### What agent-sandbox gives right now

Compared to the original `deployment.yaml`, the Sandbox CRD provides:

- **Singleton guarantee** — exactly one pod, always. No accidental scale-up.
- **Persistent pod identity** — pod is always named `pr-analyzer`, not `pr-analyzer-7f9d4-xkqzp`.
- **Lifecycle management** — controller restarts on crash, same as a Deployment.

That is currently the full benefit — a simpler, opinionated alternative to `Deployment` with
`replicas: 1`.

---

### What Kata Containers would add

Without Kata, pr-analyzer shares the host kernel with every other pod on the node.
With Kata, the pod runs inside a lightweight VM with its own kernel:

```
Without Kata:                    With Kata:
┌─────────────────────┐         ┌─────────────────────┐
│ pr-analyzer         │         │ pr-analyzer         │
│ [container]         │         │ [container]         │
│        ↓            │         │        ↓            │
│ shared host kernel  │         │  VM kernel (kata)   │
│                     │         │        ↓            │
│                     │         │  host kernel        │
└─────────────────────┘         └─────────────────────┘
```

pr-analyzer calls OpenAI, reads cluster secrets, and processes arbitrary PR diffs. If a
malformed diff or a compromised dependency triggers a container escape, Kata stops it at the VM
boundary. For a trusted first-party image on a dev cluster it is overkill; for production
handling real GitOps changes on real clusters it is worth it.

---

### What wiring up through OpenShell would add

**Benefits:**

- **Policy-governed egress** — NetworkPolicy enforced by the OpenShell supervisor. Explicitly
  allow `api.openai.com:443` and `hub-api:6443`, block everything else. Right now nothing stops
  pr-analyzer calling any external endpoint.
- **Credential brokering** — instead of reading K8s Secrets directly, the agent requests
  credentials from the gateway, which approves or denies per policy. Secrets never land in the
  pod's environment.
- **Audit trail** — gateway logs what the agent accessed and what was approved or denied.
- **Policy approval flow** — when pr-analyzer needs access to something new, it raises a request
  an operator approves. Formal change control for agent permissions.

**The catch — pr-analyzer is the wrong shape:**

OpenShell is designed for agents that initiate outbound connections. pr-analyzer is a webhook
receiver — traffic flows inward from GitHub. OpenShell's architecture routes all workload egress
through a supervisor pod and restricts the workload via NetworkPolicy:

```
workload pod (network-restricted)
      ↓ all egress through supervisor
   supervisor pod
      ↓ policy check
  api.openai.com / hub API
```

GitHub webhooks need to reach the workload inbound, but the workload is network-isolated. To
truly wire pr-analyzer through OpenShell you would need to:

1. Integrate OpenShell's Python SDK — credential requests go through the gateway, not K8s Secrets.
2. Expose the supervisor (not the workload) as the webhook ingress endpoint.
3. Have the supervisor forward inbound webhook traffic to the workload.

This is a meaningful refactor, not a config change. The egress policy and audit trail are
genuinely valuable for production — especially Tier 2 where pr-analyzer reads live cluster
secrets — but it is future work.

---

### Future architecture: two-pod split

The code has a natural seam — a fixed mandatory pipeline (always runs, same steps every PR)
feeds into an adaptive LLM-directed investigation (the real analysis work). The split maps
directly onto those two phases. It also resolves the shape mismatch with OpenShell and enables
long-term learning state.

The key correction to the intuitive framing: the split is NOT "deterministic vs LLM." The
real work — live cluster tool calls, risk judgment, findings synthesis — happens inside the
LLM loop in Pod 2. Pod 1 runs a mandatory pre-computation pipeline that gives Pod 2 a richer
starting context.

```
GitHub webhook
      │
      ▼
┌──────────────────────────────────────────┐
│  Pod 1 — Webhook + Pipeline              │
│                                          │
│  verify_signature()                      │
│  fetch_diff() → PRContext                │
│                                          │
│  classify(diff)          → pr_types      │
│  parse_placement(diff)                   │
│  resolve_clusters()      → blast_radius  │
│  get_cluster_names()     → clusters[]    │
│  validate_schemas(diff)  → schema_report │
│  check_relationships_    → relationship_ │
│    pre_agent(diff,         report        │
│    clusters)                             │
│  build_user_prompt(...)  → context       │
│                                          │
│  POST context ───────────────────────────┼──►
│                                          │   │
│  ◄── final_output ───────────────────────┼───┘
│                                          │
│  post_comment() → GitHub PR              │
│                                          │
│  (future: long-term memory / learning)   │
└──────────────────────────────────────────┘
                                           │
                POST context               │
                                           ▼
                          ┌────────────────────────────────┐
                          │  Pod 2 — LLM Agent             │
                          │  (under OpenShell governance)  │
                          │                                │
                          │  agent = Agent(                │
                          │    instructions=system_prompt, │
                          │    tools=skills)               │
                          │                                │
                          │  Runner.run(agent,             │
                          │    input=context,              │
                          │    max_turns=N)                │
                          │                                │
                          │  LLM decides adaptively:       │
                          │  · check_object_ownership()    │
                          │  · resolve_argocd_conflict()   │
                          │  · resolve_configpolicy_       │
                          │      conflict()                │
                          │  · fetch_object_from_cluster() │
                          │  · ... (any registered tool)   │
                          │                                │
                          │  returns final_output          │
                          └────────────────────────────────┘
```

**Pod 1** stays outside OpenShell — it is a webhook receiver and owns all GitHub interaction.
It also owns long-term state: past PR analyses, risk outcomes, cluster context cache, policy
change history. This memory informs future prompt context and can improve analysis quality over
time.

**Pod 2** runs under OpenShell governance — it is purely outbound. OpenShell controls exactly
what it can reach (`api.openai.com`, hub API) and brokers credentials at runtime. It can be
ephemeral: spun up per PR by OpenShell, torn down after the analysis completes. That is the
true agent-sandbox pattern.

**Shared state** between the two pods is the key design question. Options:
- A PVC mounted by both — agent-sandbox natively supports persistent volume claims per Sandbox
- A lightweight database (SQLite on a shared PVC, or PostgreSQL as an external service)
- A Redis instance for fast shared context

The handoff protocol (Pod 1 → Pod 2) also needs design: internal HTTP call, a message queue,
or directly via the OpenShell SDK which can pass context into a spawned sandbox.

---

## References

- [OpenShell Kubernetes setup](https://docs.nvidia.com/openshell/latest/kubernetes/setup)
- [kubernetes-sigs/agent-sandbox releases](https://github.com/kubernetes-sigs/agent-sandbox/releases)
- [ai-openshell/openshell](https://github.com/ai-openshell/openshell)
