# Layer E: Read-Only Alert-Triage Agent over MCP

An autonomous, strictly **read-only** SRE alert-triage service deployed on top of the Centralized Observability Platform (Layers A–D) via **Argo CD GitOps** (sync wave 7, app `triage-agent`, enabled by `triageAgentEnabled: true` in `gitops/apps/values.yaml`). When a Prometheus alert fires (or is posted to `POST /alert`), the FastAPI service (`triage-agent`, port `8080`) investigates the incident through three isolated **read-only MCP servers** (Prometheus, Elasticsearch, Kubernetes) and produces a structured, evidence-backed `TriageNote` with suggested read-only `kubectl` commands for a human operator.

> **Core Security Invariant:** The agent reads evidence and proposes actions; it **never** mutates the cluster and **never** reads Kubernetes Secrets or ConfigMaps.

---

## Current Status & Verified Baseline

All phases (Phases 0–5, GitOps migration, and Container CI-to-GitOps via GHCR) are **Completed ✅** and verified end-to-end on the local `floci-gcp` + `k3s` cluster (`main`):

- **Container CI-to-GitOps (`.github/workflows/triage-images.yml`):** Builds `linux/amd64` images, scans with **Trivy** (blocking on fixable `CRITICAL` CVEs), pushes immutable `:sha-<7chars>` and `:latest` tags to GHCR, and auto-commits updated tags to `gitops/manifests/triage/` (`[skip ci]`).
- **GitOps Deployment:** `triage-agent` Argo CD Application `Synced` + `Healthy` (4/4 pods `1/1 Running` in namespace `triage`).
- **Smoke Test (`make smoke`):** **39 / 39 passed**, including Layer E deployment readiness, RBAC `kubectl auth can-i` assertions, `/healthz`, and `/metrics`.
- **Fault-Injection Evaluation (`make triage-eval`):** **4 / 4 hit rate** across live faults (`CrashLoopBackOff`, `ImagePullBackOff`, `OOMKilled`, `ReadinessProbe`).

For live demo / defense commands and expected outputs, see [`docs/DEMO_DEFENSE_RUNBOOK.md`](../docs/DEMO_DEFENSE_RUNBOOK.md#5-layer-e--ai-alert-triage-agent--mcp-servers).

---

## GitOps Deployment & Runtime Architecture

| Component | Port | Image (`imagePullPolicy: IfNotPresent`) | ServiceAccount & Token | Secrets (`triage` ns, from SealedSecrets) |
|---|---|---|---|---|
| `prometheus-mcp` | `8001` | `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` | `prometheus-mcp` (`automountServiceAccountToken: false`) | none |
| `elasticsearch-mcp` | `8002` | `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` | `elasticsearch-mcp` (`automountServiceAccountToken: false`) | `triage-es-credentials` (`username`, `password` for ES HTTP Basic Auth) |
| `kubernetes-mcp` | `8003` | `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` | `kubernetes-mcp` (bound to `ClusterRole/obs-triage-reader`) | none |
| `triage-agent` | `8080` | `ghcr.io/zeyad200445/obs-triage-agent:sha-<7>` | `triage-agent` (`automountServiceAccountToken: false`) | `triage-llm-credentials` (`api_key` -> `TRIAGE_LLM_API_KEY`) |

- **Manifests:** [`gitops/manifests/triage/`](../gitops/manifests/triage/) (`rbac-pvc.yaml`, `mcp-servers.yaml`, `triage-agent.yaml`, `runbooks-configmap.yaml`).
- **Namespace & Secrets:** The `triage` namespace is created in wave 0 (`platform-base`) so `triage-es-credentials` and `triage-llm-credentials` (sealed by `scripts/seal-secrets.sh` into `gitops/secrets/<env>/`) decrypt before wave 7 syncs.
- **Persistence:** Reports (`<fingerprint>.json` and `<fingerprint>.md`) are written to PVC `triage-reports-pvc` (1Gi) mounted at `/data/triage`.
- **Alertmanager Webhook:** Configured in `gitops/values/kube-prometheus-stack/values-{local,gke}.yaml` to route `severity=~"warning|critical"` to `http://triage-agent.triage.svc.cluster.local:8080/alert`. (Alertmanager is disabled in `values-local.yaml` to save RAM, so local testing injects alerts directly via `POST /alert`.)

### Read-Only Security Invariant
1. **Least-Privilege RBAC (`gitops/manifests/triage/rbac-pvc.yaml`):** `ClusterRole/obs-triage-reader` grants only `get`, `list`, `watch` on `pods`, `pods/log`, `events`, `services`, `namespaces`, `deployments`, `replicasets`, `statefulsets`, `daemonsets`. **No `secrets`, no `configmaps`, no mutating verbs.**
2. **Token Isolation:** Only `kubernetes-mcp` mounts a ServiceAccount token; `triage-agent`, `prometheus-mcp`, and `elasticsearch-mcp` set `automountServiceAccountToken: false`.
3. **Code-Enforced Boundaries:** `kube-system` is blocked in MCP server code (`TRIAGE_ALLOWED_NAMESPACES`); query length, time windows, series count, and log bytes are hard-capped in Python.
4. **Audit Without Leakage (`AuditHooks`):** `agents/triage-agent/app/agent.py` logs `tool_start` / `tool_end` JSON lines with tool name, `call_index`, `result_bytes`, and a 16-char `result_sha256` — never raw log bodies.

---

## Implementation Roadmap & Phases

### Phase 0 — Preparation, Model Selection & Branching (Completed ✅)
1. **LLM Selection & Verification:** Configured Google AI Studio's OpenAI-compatible endpoint (`https://generativelanguage.googleapis.com/v1beta/openai/`) with **`gemini-3.5-flash-lite`** as the default (avoiding local 7B–8B RAM contention on a 16 GB host running k3s + ELK + Prometheus). Switching to Ollama or any other OpenAI-compatible provider requires only changing `TRIAGE_LLM_BASE_URL` / `TRIAGE_LLM_MODEL`.
2. **Cluster Baseline:** Verified `floci-gcp` + `rancher/k3s` and all pods across `logging`, `monitoring`, and `workload`.

### Phase 1 — Project Layout & Three Read-Only MCP Servers (Completed ✅)
Separated data access from LLM reasoning with three independent `FastMCP` servers enforcing hard limits in code:
1. **Prometheus MCP (`agents/mcp-servers/prometheus_mcp.py`, port `8001`):**
   - Tools: `query`, `query_range`, `get_alerts`.
   - Hard limits: max PromQL length `500` chars, max range `120` min, `15s` HTTP timeout, max `25` series.
2. **Elasticsearch MCP (`agents/mcp-servers/elasticsearch_mcp.py`, port `8002`):**
   - Tool: `search_logs(namespace, pod?, level?, text?, minutes, size)`.
   - Hard limits: index pinned to `logstash-k8s-*`, namespace allowlist (`workload,monitoring`), max `60` min window, max `50` hits, HTTP Basic Auth from `triage-es-credentials`.
3. **Kubernetes MCP (`agents/mcp-servers/kubernetes_mcp.py`, port `8003`):**
   - Tools: `get_pod`, `describe_pod`, `list_events`, `get_pod_logs`, `get_workload_status`.
   - Hard limits: read-only verbs only, namespace allowlist (`workload,monitoring,logging`), log tail capped at `50` lines / `4096` bytes.

### Phase 2 — Agent Loop, Runbooks & Guardrails (Completed ✅)
Implemented inside `agents/triage-agent/app/` using **OpenAI Agents SDK**:
1. **Structured Schemas (`schemas.py`):** `AlertmanagerPayload`, `AlertItem`, `TriageNote` (`summary`, `evidence[]`, `likely_cause`, `confidence: low|medium|high`, `suggested_commands[]`), and `TriageRecord`.
2. **System Prompt & Runbooks (`prompts.py`):** Prompt-injection guardrails treating tool outputs/logs as untrusted data; five runbooks matching the platform's `PrometheusRule` alerts (`WorkloadPodCrashLooping`, `LogstashNotIngesting`, `FilebeatDown`, `ElasticsearchClusterUnhealthy`, `GCPExporterDown`), mounted from `ConfigMap/triage-runbooks` at `/etc/triage-runbooks`.
3. **Agent Execution & Audit (`agent.py`):** Connects to all 3 MCP servers via `MCPServerStreamableHttp`, enforces `TRIAGE_MAX_TOOL_CALLS=8` (`max_turns=10`) and `TRIAGE_RUN_TIMEOUT=120s`, injects Gemini 3.x `thought_signature` via an `httpx` request hook, retries once on malformed output, and logs `AuditHooks` SHA-256 summaries.

### Phase 3 — FastAPI Service, Webhook Sink & Self-Metrics (Completed ✅)
1. **FastAPI Service (`agents/triage-agent/app/main.py`, port `8080`):**
   - `POST /alert`: accepts Alertmanager v4 webhooks, applies 10-minute per-fingerprint cooldown (`TRIAGE_COOLDOWN_MINUTES=10`), queues firing alerts sequentially via `asyncio.Queue`.
   - `GET /triage/{fingerprint}`: returns the stored `TriageRecord` (from memory or `/data/triage/<fp>.json`).
   - `GET /healthz`: probes all three MCP servers (`prometheus_mcp`, `elasticsearch_mcp`, `kubernetes_mcp`).
   - `GET /metrics`: exposes `triage_runs_total{alertname,outcome}`, `triage_duration_seconds{alertname}`, and `triage_tool_calls_total{alertname}` (scraped via `ServiceMonitor/triage-agent`).
2. **Containerization:** Non-root `Dockerfile`s for `obs-mcp-servers:local` and `obs-triage-agent:local`.

### Phase 4 — GitOps Migration, SealedSecrets & Container CI-to-GitOps (Completed ✅)
Migrated from legacy Ansible templates to full Argo CD GitOps + automated GHCR publishing:
1. **Manifests:** `gitops/manifests/triage/` deployed by wave-7 Argo CD app `gitops/apps/templates/triage-agent.yaml`.
2. **Container CI-to-GitOps (`.github/workflows/triage-images.yml`):** Builds `linux/amd64` images, scans with Trivy (blocking on fixable `CRITICAL` CVEs), pushes immutable `:sha-<7chars>` and `:latest` tags to GHCR (`ghcr.io/zeyad200445/obs-{mcp-servers,triage-agent}`), and auto-commits updated tags to `gitops/manifests/triage/` (`[skip ci]`).
3. **SealedSecrets:** `scripts/seal-secrets.sh` seals `triage-es-credentials` and `triage-llm-credentials` into `gitops/secrets/<env>/`, synced by wave-0 `platform-base`.
4. **Makefile & Smoke Test:** `make triage-deploy` (GitOps hard-refresh), `make triage-logs`, `make triage-eval`, `make triage-build` (optional local-only dev fallback), and Section 7 of `scripts/smoke-test.sh`.

### Phase 5 — Evaluation Harness & Live Fault Injection (Completed ✅ — 4/4 Verified)
`agents/eval/run_eval.py` (`make triage-eval`) injects 4 live faults into namespace `workload`, triggers `POST /alert`, polls `GET /triage/{fingerprint}`, scores the returned `TriageNote` against expected root-cause keywords, and cleans up each fault pod:

| # | Fault Manifest (`agents/eval/faults/`) | Scenario | Verified Result |
|---|---|---|---|
| 1 | `crashloop.yaml` | `CrashLoopBackOff` (DB connection refused on port 3306) | PASS |
| 2 | `image-pull.yaml` | `ImagePullBackOff` (invalid registry / image) | PASS |
| 3 | `oom.yaml` | `OOMKilled` (exceeds `32Mi` memory limit, exit code `137`) | PASS |
| 4 | `bad-probe.yaml` | `ReadinessProbe` failure (unhealthy probe on port `9999`) | PASS |

---

## Quick Usage

```bash
export KUBECONFIG=$PWD/.floci/kubeconfig
make triage-deploy    # Hard-refresh Argo CD root + triage-agent apps (pulls immutable GHCR images)
make triage-logs      # Tail JSON AuditHooks + triage_complete logs
make triage-eval      # Run 4/4 fault-injection eval (requires agents/.venv with httpx)
# Optional local dev fallback (only when testing uncommitted agents/ changes offline):
# make triage-build   # Build obs-mcp-servers:local & obs-triage-agent:local and import into k3s
```
