# Centralized Observability Platform

A Kubernetes-native logging, metrics and AI-assisted alert-triage platform for Google Cloud, built the
"local first, cloud second" way: the Terraform code and the whole GitOps tree are exercised against the
`floci-gcp` emulator (a real `rancher/k3s` cluster in Docker) on a laptop before a single billable GCP resource
is created, then promoted to real GKE by switching one Terraform directory and one `env` value.

Any workload scheduled into the cluster has its logs shipped, Grok-parsed and indexed into Elasticsearch
automatically, its node, cluster and cloud metrics scraped into Prometheus and graphed in Grafana, and its
alerts investigated by a strictly read-only AI triage agent. No application code changes are required.

> **Delivery model:** `Terraform` (infra) -> `Ansible` (bootstrap only, `make deploy`) -> **Argo CD App-of-Apps**
> (everything else, from git) with credentials as **SealedSecrets** (`scripts/seal-secrets.sh`).
> Ansible no longer deploys any platform component.
>
> **Defending / demoing this project?** Use [`docs/DEMO_DEFENSE_RUNBOOK.md`](docs/DEMO_DEFENSE_RUNBOOK.md): every proof
> as *question -> command -> under the hood -> expected output*.

---

## Table of contents

1. [What gets built](#1-what-gets-built)
2. [Prerequisites](#2-prerequisites)
3. [Local run, step by step](#3-local-run-step-by-step)
4. [Verifying the platform](#4-verifying-the-platform)
5. [Promotion to real GCP](#5-promotion-to-real-gcp)
6. [Repository layout](#6-repository-layout)
7. [Configuration reference](#7-configuration-reference)
8. [Troubleshooting](#8-troubleshooting)
9. [Teardown](#9-teardown)
10. [Layer E: Read-Only SRE Alert-Triage Agent](#10-layer-e--read-only-sre-alert-triage-agent)
11. [GitOps architecture, Sealed Secrets & CI](#11-gitops-architecture-sealed-secrets--ci)
12. [Verified baseline & local-vs-GKE differences](#12-verified-baseline--local-vs-gke-differences)

---

## Architecture & Live Proof

### Two Execution Modes

This repository supports two first-class execution modes using the **exact same** Terraform modules, Ansible bootstrap, SealedSecrets workflow, and Argo CD GitOps manifests:

| Mode | Infrastructure | Cluster & Transport | Triage Images | Use Case |
|---|---|---|---|---|
| **1. Local Zero-Cost Emulation** | `terraform/environments/local` + `floci-gcp` | Docker-backed `rancher/k3s`, `env=local`, ES over `http://`, Alertmanager off | Pulled from **GHCR** (`:sha-<7>`) automatically (`make triage-build` is an optional local dev fallback) | Fast, zero-cost laptop development & defense demos |
| **2. Live Cloud Deployment** | `terraform/environments/gcp` (real GCP) | Managed **GKE** + Workload Identity, `env=gke`, ES over `https://`, Alertmanager on | Pulled from **GHCR** (`:sha-<7>`) automatically by Argo CD | Production-style cloud verification on GCP |

```mermaid
flowchart TB
  subgraph CI["Container CI-to-GitOps Loop (.github/workflows/triage-images.yml)"]
    CODE["Push to agents/**<br/>or workflow_dispatch"] --> BLD["Build linux/amd64<br/>obs-mcp-servers + obs-triage-agent"]
    BLD --> TRV["Trivy CVE Scan<br/>fail on fixable CRITICAL"]
    TRV --> GHCR["Push to GHCR<br/>:sha-7chars + :latest"]
    GHCR --> BUMP["Auto-commit immutable tags<br/>gitops/manifests/triage/ [skip ci]"]
  end
  subgraph A["Layer A: Infrastructure (Terraform)"]
    TF["terraform/environments/local or gcp<br/>VPC, IAM, GKE (floci k3s locally)"]
  end
  TF --> BOOT["make deploy: Ansible bootstrap<br/>Argo CD Core v2.13.3, Sealed Secrets v0.27.3,<br/>default AppProject, gitops/root-app.yaml"]
  BOOT --> ROOT["Argo CD app: root (App-of-Apps, targetRevision: main)<br/>renders gitops/apps, 9 children, 10 apps total"]
  BUMP -. "GitOps sync" .-> W7
  ROOT --> W0["wave 0 platform-base<br/>namespaces, quotas, RBAC, 7 SealedSecrets"]
  W0 --> W1["wave 1 elasticsearch"] --> W2["wave 2 logstash"] --> W3["wave 3 filebeat + kibana"]
  W3 --> W4["wave 4 kube-prometheus-stack"] --> W5["wave 5 gcp-exporter"] --> W6["wave 6 smoke-test (PostSync Job)"]
  W6 --> W7["wave 7 triage-agent (Layer E)"]
  subgraph C["Layer C: logging"]
    NG["nginx pods"] --> FB["Filebeat DS"] --> LS["Logstash :5044 (Grok)"] --> ES["Elasticsearch :9200<br/>logstash-k8s-*"] --> KB["Kibana :5601"]
  end
  subgraph D["Layer D: metrics"]
    EX["node-exporter, kube-state-metrics,<br/>gcp-stackdriver-exporter, nginx exporter"] --> PR["Prometheus :9090"] --> GR["Grafana"]
    PR --> AM["Alertmanager (GKE only)"]
  end
  subgraph E["Layer E: triage (read-only)"]
    TA["triage-agent :8080"] --> M1["prometheus-mcp :8001"]
    TA --> M2["elasticsearch-mcp :8002"]
    TA --> M3["kubernetes-mcp :8003"]
  end
  AM -- "webhook POST /alert" --> TA
  M1 --> PR
  M2 --> ES
```

The original design diagrams below predate the GitOps migration (they show the component topology, which is
unchanged); the Mermaid chart above is authoritative for the delivery path.

### Component topology (ELK + Prometheus/Grafana + VProfile)
![GKE ELK and Prometheus Monitoring Architecture](docs/images/architecture.png)

### Authentication, RBAC & Workload Identity Flow
![GKE Observability Authentication and Permissions Flow](docs/images/auth-rbac-flow.png)

### End-to-End Verification Screenshots (Local `floci-gcp` + `k3s`)
| Automated Smoke Test (`smoke-test.sh`) | Kibana Discover (Parsed Logs) | Grafana Dashboards |
| :---: | :---: | :---: |
| ![Smoke Test](docs/images/smoke-test.png) | ![Kibana](docs/images/kibana-logs.png) | ![Grafana](docs/images/grafana-dashboard.png) |

### Live GKE Verification Screenshots (Proposal 2)
> Placeholders ready for live GCP / GKE captures under `docs/images/gke/`.

| Grafana (Live GKE Metrics & Workload Identity) | Kibana Discover (Live GKE Parsed Logs) |
| :---: | :---: |
| *Pending capture: `docs/images/gke/grafana-gke.png`* | *Pending capture: `docs/images/gke/kibana-gke.png`* |

| Argo CD Apps (`10/10 Synced + Healthy`) | Layer E Triage Agent (`TriageNote` & `4/4` Eval) |
| :---: | :---: |
| *Pending capture: `docs/images/gke/argocd-gke.png`* | *Pending capture: `docs/images/gke/triage-agent-gke.png`* |

---

## 1. What gets built

### Argo CD applications (10 = `root` + 9 children, sync waves 0-7)

| Wave | Application | Source in git | What it deploys |
|---|---|---|---|
| n/a | `root` | `gitops/root-app.yaml` -> `gitops/apps` (Helm chart) | The 9 child Applications below |
| 0 | `platform-base` | `gitops/manifests/platform-base/<env>` + `gitops/secrets/<env>` | Namespaces (`workload`, `logging`, `monitoring`, `triage`), quotas, RBAC, all SealedSecrets |
| 1 | `elasticsearch` | `elastic/elasticsearch` 8.5.1 + `gitops/values/elasticsearch` | Elasticsearch StatefulSet |
| 2 | `logstash` | `elastic/logstash` + `gitops/values/logstash` | Logstash with the Grok pipeline |
| 3 | `filebeat` | `elastic/filebeat` + `gitops/values/filebeat` | Filebeat DaemonSet |
| 3 | `kibana` | `gitops/manifests/kibana` (native manifests, **not** a Helm chart) | Kibana Deployment/Service/ConfigMap |
| 4 | `kube-prometheus-stack` | chart 65.5.1 + `gitops/values/kube-prometheus-stack` | Prometheus, Grafana, node-exporter, kube-state-metrics, alert rules |
| 5 | `gcp-exporter` | `gitops/manifests/gcp-exporter/<env>` | Stackdriver exporter (+ NetworkPolicy) |
| 6 | `smoke-test` | `gitops/hooks` | PostSync Job `gitops-smoke-test` (ES, Kibana, Prometheus checks) |
| 7 | `triage-agent` | `gitops/manifests/triage` | Layer E: 3 MCP servers + triage agent (GHCR `:sha-<7>`) |

All apps use `syncPolicy.automated` with `prune: true`, `selfHeal: true`, `CreateNamespace`, `ServerSideApply`, and track
`targetRevision: main`.

### Component summary (namespaces, services, ports, auth)

| Namespace | Component (Service name) | Port | Auth / secrets | Notes |
|---|---|---|---|---|
| `argocd` | Argo CD Core (no `argocd-server`, no UI) | n/a | n/a | Observe with `kubectl -n argocd get applications` |
| `kube-system` | `sealed-secrets-controller` | 8080 | holds the decryption key | Default name `kubeseal` expects |
| `logging` | `elasticsearch-master` | 9200 | `elasticsearch-master-credentials` (user `elastic`) | `http://` locally, `https://` on GKE |
| `logging` | `logstash` | 5044 (beats) | `logstash-es-credentials` | Grok -> index `logstash-k8s-YYYY.MM.dd` |
| `logging` | `filebeat` (DaemonSet) | n/a | n/a | hostPath read-only |
| `logging` | `kibana-kibana` | 5601 | `kibana-credentials` (Kibana runs as `kibana_system`) | Probes `/login` (`/api/status` returns 401 with security on) |
| `monitoring` | `kube-prometheus-stack-prometheus` | 9090 | none | 15s scrape |
| `monitoring` | `kube-prometheus-stack-grafana` | 80 -> 3000 | `grafana-admin-credentials`, `grafana-es-credentials` | |
| `monitoring` | node-exporter / kube-state-metrics / `gcp-stackdriver-exporter` | 9100 / 8080 / 9255 | Workload Identity (GKE) | Exporter scrapes every 5 min (cost) |
| `monitoring` | Alertmanager | 9093 | none | **Enabled only in `values-gke.yaml`**; routes `warning\|critical` to the triage webhook |
| `workload` | `nginx-demo` (+ `nginx-exporter` :9113) | 80 | none | Test workload; `workloads/vprofile.yaml` is an alternative |
| `triage` | `prometheus-mcp` / `elasticsearch-mcp` / `kubernetes-mcp` | 8001 / 8002 / 8003 | `triage-es-credentials` (ES Basic Auth) for `elasticsearch-mcp` | `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` |
| `triage` | `triage-agent` | **8080** | `triage-llm-credentials` (`api_key` -> `TRIAGE_LLM_API_KEY`, Gemini) | `ghcr.io/zeyad200445/obs-triage-agent:sha-<7>`; PVC `triage-reports-pvc` at `/data/triage` |

SealedSecrets (7, all in `gitops/secrets/<env>/`): `elasticsearch-master-credentials`, `kibana-credentials`,
`logstash-es-credentials` (ns `logging`); `grafana-admin-credentials`, `grafana-es-credentials` (ns `monitoring`);
`triage-es-credentials`, `triage-llm-credentials` (ns `triage`).

Roles: `ClusterRole/obs-triage-reader` (read-only, **no secrets/configmaps**) bound **only** to ServiceAccount
`triage/kubernetes-mcp`; the Terraform IAM module creates `obs-gke-node-sa` (telemetry writer),
`obs-gcp-exporter-sa` (`roles/monitoring.viewer`) and a Workload Identity binding.

### Layer A - infrastructure (Terraform)

| Resource | Module | Notes |
|---|---|---|
| Custom VPC + regional subnet | `modules/vpc` | One primary CIDR for nodes, two secondary CIDRs for Pods and Services (VPC-native alias IPs) |
| Firewall rules | `modules/vpc` | Intra-cluster east-west, control-plane to webhooks, scoped admin access |
| GKE cluster | `modules/gke` | VPC-native, Workload Identity enabled, default node pool removed |
| Managed node pool | `modules/gke` | Dedicated node service account, `cloud-platform` scope |
| `obs-gke-node-sa` | `modules/iam` | Telemetry **writer** roles only |
| `obs-gcp-exporter-sa` | `modules/iam` | `roles/monitoring.viewer` only |
| Workload Identity binding | `modules/iam` | `roles/iam.workloadIdentityUser` for `monitoring/gcp-exporter-sa` |

### Layer B - GitOps (Ansible bootstrap + Argo CD + SealedSecrets)

`make deploy` runs `ansible/playbook.yml`, which only creates the `argocd` namespace, installs Argo CD Core `v2.13.3`,
installs Sealed Secrets `v0.27.3` (official `controller.yaml`), creates the `default` AppProject and applies
`gitops/root-app.yaml`. Argo CD then reconciles everything under [`gitops/`](gitops/). See
[section 11](#11-gitops-architecture-sealed-secrets--ci) and [`gitops/README.md`](gitops/README.md).

### Layer C - logging pipeline (`logging` namespace)

```
nginx pod stdout
  -> containerd writes /var/log/pods/**.log  (symlinked from /var/log/containers)
     -> Filebeat DaemonSet  (hostPath read-only, adds Kubernetes metadata)
        -> Logstash :5044   (beats input -> grok filter -> elasticsearch output)
           -> Elasticsearch :9200  (StatefulSet + PVC, index logstash-k8s-YYYY.MM.dd)
              -> Kibana :5601
```

Grok turns one opaque line into `timestamp`, `client_ip`, `http_method`, `request_path`, `http_status`,
`bytes_sent`, `log_level` and `raw_message`.

### Layer D - metrics pipeline (`monitoring` namespace)

```
node /proc,/sys  -> Node Exporter DaemonSet :9100         --.
Kubernetes API   -> Kube State Metrics Deployment :8080   --+-> Prometheus :9090 -> Grafana :3000
Cloud Monitoring -> GCP Stackdriver Exporter :9255        --'   (StatefulSet + PVC, 15s scrape)
nginx pods (annotations prometheus.io/*, :9113) ----------'
```

Alert rules (`additionalPrometheusRulesMap.observability-platform`): `FilebeatDown`, `LogstashNotIngesting`,
`ElasticsearchClusterUnhealthy`, `GCPExporterDown`, `WorkloadPodCrashLooping`.

### Layer E - Read-Only SRE Alert-Triage Agent (`triage` namespace, GitOps wave 7)

Alertmanager webhook -> `triage-agent` (FastAPI `:8080`, OpenAI Agents SDK + `gemini-3.5-flash-lite` via Google's
OpenAI-compatible endpoint) -> 3 read-only MCP servers (`prometheus-mcp:8001`, `elasticsearch-mcp:8002`,
`kubernetes-mcp:8003`) -> `TriageNote` stored on a PVC (`/data/triage`) and exposed on `GET /triage/{fingerprint}`,
plus Prometheus `/metrics`. Enabled by `triageAgentEnabled: true` in `gitops/apps/values.yaml`. Details in
[section 10](#10-layer-e--read-only-sre-alert-triage-agent) and [`agents/README.md`](agents/README.md).

---

## 2. Prerequisites

| Tool | Minimum | Check |
|---|---|---|
| Docker Engine + Compose v2 | 24.0 | `docker compose version` |
| Terraform | 1.6.0 | `terraform version` |
| kubectl | 1.28 | `kubectl version --client` |
| Helm | 3.12 | `helm version` |
| Ansible | 2.15 (core) | `ansible --version` |
| Python | 3.9 | `python3 --version` |
| `make`, `curl`, `jq` | any | `make -v` |

Python libraries the `kubernetes.core` collection imports:

```bash
pip install "kubernetes>=28.1.0" "PyYAML>=6.0" "jsonpatch>=1.33"
```

Ansible collections (the Makefile does this for you, but you can run it early):

```bash
ansible-galaxy install -r ansible/requirements.yml
```

Your Docker daemon needs roughly **8 GB of RAM and 4 CPUs** available.
Elasticsearch, Prometheus, Grafana, Kibana and Logstash inside one k3s
container is not a light footprint.

---

## 3. Local run, step by step

### 3.1 Clone and enter

```bash
git clone https://github.com/Zeyad200445/centralized-observability-platform.git centralized-observability-platform
cd centralized-observability-platform
```

### 3.2 Start the emulator

```bash
make up
```

This runs `docker compose up -d` and then blocks on
`scripts/wait-for-emulator.sh`, which polls
`http://localhost:4588/_floci-gcp/health` **and verifies that
`/var/run/docker.sock` is actually mounted into the container**. That second
check matters: GKE is a Docker-backed service in floci-gcp. Without the
socket, cluster creation degrades to a mock object with no reachable API
server and everything downstream fails in a confusing way.

Verify by hand if you like:

```bash
curl -s http://localhost:4588/_floci-gcp/health
curl -s http://localhost:4588/_floci-gcp/info
docker compose ps
```

### 3.3 Provision the infrastructure

```bash
make local-apply
```

Equivalent to:

```bash
export GOOGLE_OAUTH_ACCESS_TOKEN=floci-mock-access-token
terraform -chdir=terraform/environments/local init
terraform -chdir=terraform/environments/local apply -auto-approve -parallelism=1
```

**`-parallelism=1` is not optional.** Both the emulator's IAM policy store
and real GCP's `google_project_iam_member` do read-modify-write against a
single project policy document. Concurrent writes drop bindings silently, and
you find out weeks later when the exporter cannot read metrics.

While this runs, watch the emulator start a real k3s container:

```bash
docker ps --filter "name=obs-"
docker logs -f floci-gcp
```

Inspect what was created:

```bash
make local-output
terraform -chdir=terraform/environments/local state list
```

### 3.4 Generate the kubeconfig

```bash
make kubeconfig
```

Writes `terraform output -raw kubeconfig` to `.floci/kubeconfig`, chmods it to
`600` and immediately runs `kubectl get nodes` against it. You should see one
`Ready` node.

```bash
export KUBECONFIG=$PWD/.floci/kubeconfig
kubectl get nodes -o wide
kubectl cluster-info
```

### 3.5 Bootstrap GitOps and deploy the observability stacks

Argo CD pulls from GitHub, so everything below must be committed and pushed
(apps track the branch set in `gitops/root-app.yaml`).

```bash
make deploy                      # 1. bootstrap: Argo CD core + Sealed Secrets + root app
make seal                        # 2. encrypt credentials -> gitops/secrets/local/
git add gitops/secrets && git commit -m "chore(secrets): seal local" && git push
make gitops-sync                 # 3. hard-refresh Argo CD
make gitops-wait                 # 4. block until every app is Synced + Healthy
make gitops-status               #    wave / sync / health table
```

`make deploy` is equivalent to:

```bash
ansible-galaxy install -r ansible/requirements.yml
KUBECONFIG=$PWD/.floci/kubeconfig ansible-playbook \
  -i ansible/inventory/hosts.ini ansible/playbook.yml \
  -e kubeconfig_path=$PWD/.floci/kubeconfig
```

`make seal` runs `scripts/seal-secrets.sh local`; it reads `ELASTIC_PASSWORD` and
`GRAFANA_ADMIN_PASSWORD` (required), `KIBANA_ENCRYPTION_KEY` (generated if unset: pass your previous key to avoid
rotating it) and `GEMINI_API_KEY` (optional; if unset the `triage-llm-credentials` secret is skipped) from the
environment (or prompts), and needs `kubeseal`. It writes 7 SealedSecrets. First sync takes 10-20 minutes, almost
all of it pulling images.

Change the platform by changing `gitops/` in git, never with `kubectl`
(`selfHeal: true` reverts manual changes). To inspect what Helm renders:

```bash
helm template elasticsearch elastic/elasticsearch --version 8.5.1 -f gitops/values/elasticsearch/values-local.yaml
```

### 3.6 Deploy the test workload

```bash
make workload
```

Starts `nginx-demo` (2 replicas, with a Prometheus exporter sidecar), a
`load-generator` producing a steady 200/404/500 mix, and an `app-logger`
emitting levelled application logs including a multi-line stack trace.

### 3.6b Verify Layer E (triage agent)

Argo CD (wave 7, app `triage-agent`) automatically pulls the CI-published immutable GHCR images
(`ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` and `ghcr.io/zeyad200445/obs-triage-agent:sha-<7>`) on both
local `k3s` and real `GKE` — no local `docker build` or `ctr import` is required. Seal with `GEMINI_API_KEY`
exported so `triage-llm-credentials` exists.

```bash
make triage-deploy       # hard-refresh root + triage-agent (GitOps), then list pods in ns triage
make triage-eval         # 4 live fault injections; needs agents/.venv (see agents/README.md)
make triage-logs         # tail the audit log
# Optional local dev fallback (only if iterating on agents/ offline without pushing to CI):
# make triage-build      # builds obs-mcp-servers:local + obs-triage-agent:local & imports into k3s
```

### 3.7 Full bring-up in one command

```bash
make all
```

Runs `gitops-secrets-check -> up -> local-apply -> kubeconfig -> deploy -> gitops-wait -> workload -> smoke`.
Because Layer E images are pulled from GHCR, all 10 Argo CD apps (`GITOPS_APPS=10`) converge automatically
without manual image builds.
SealedSecrets must already be committed for the target environment (`gitops-secrets-check` fails fast with instructions otherwise), because Argo CD cannot bring up Elasticsearch without them.

---

## 4. Verifying the platform

### 4.1 Automated

```bash
make smoke
```

Verified baseline: **39 passed, 0 failed** (see [section 12](#12-verified-baseline--local-vs-gke-differences)).
`scripts/smoke-test.sh` checks the emulator health endpoint and the socket
mount, that nodes are `Ready`, that every pod in `logging`, `monitoring` and
`workload` is `Running` with all containers ready, drives real HTTP 200 and
404 requests through nginx, waits for propagation, then queries Elasticsearch
for documents with parsed `http_status`, `client_ip` and `request_path`
fields, asks Prometheus whether the three exporters are `UP`, and (when the `triage` namespace exists) checks the 4 triage
deployments, 3 RBAC assertions (`kubernetes-mcp` can get pods, cannot get secrets, cannot delete pods), `/healthz`
and `/metrics`. Each proof is also explained in `docs/DEMO_DEFENSE_RUNBOOK.md`.

Exit code `0` means both pipelines are live end to end.

> **Multi-Tier Workload Verification (`VProfile`):** On the `feat/vprofile-k8s-observability` branch, `scripts/smoke-test.sh` also validates the full 5-tier **VProfile** application (`vproweb`, `vproapp`, `vprodb`, `vprocache01`, `vpromq01`) by generating live HTTP 200/404 traffic, verifying Logstash Grok parsing (`client_ip`, `http_method`, `request_path`, `http_status`, `bytes_sent`) and Kubernetes metadata enrichment in Elasticsearch, and running PromQL queries against Prometheus targets.

### 4.2 By hand - logging

```bash
export KUBECONFIG=$PWD/.floci/kubeconfig

# Elasticsearch
kubectl -n logging port-forward svc/elasticsearch-master 9200:9200 &
ES_PW=$(kubectl -n logging get secret elasticsearch-master-credentials -o jsonpath='{.data.password}' | base64 -d)

curl -s -u elastic:$ES_PW 'http://localhost:9200/_cat/indices?v'
curl -s -u elastic:$ES_PW 'http://localhost:9200/_cluster/health?pretty'

# Prove Grok actually split the line into fields
curl -s -u elastic:$ES_PW -H 'Content-Type: application/json' \
  -XPOST 'http://localhost:9200/logstash-k8s-*/_search?pretty&size=2' -d '{
    "query": { "bool": { "filter": [
      { "term": { "http_status": 404 } },
      { "exists": { "field": "client_ip" } }
    ]}}
  }'

# Count by status code
curl -s -u elastic:$ES_PW -H 'Content-Type: application/json' \
  -XPOST 'http://localhost:9200/logstash-k8s-*/_search?pretty&size=0' -d '{
    "aggs": { "by_status": { "terms": { "field": "http_status" } } }
  }'
```

Kibana:

```bash
make kibana            # port-forward to http://localhost:5601
```

Log in as `elastic` with the password above. Create a data view for
`logstash-k8s-*` with time field `@timestamp`, then query in KQL:

```
http_status >= 400 and kubernetes.namespace : "workload"
log_level : "ERROR"
request_path : "/generate-404"
```

### 4.3 By hand - metrics

```bash
make prometheus        # http://localhost:9090
```

```bash
curl -s 'http://localhost:9090/api/v1/targets?state=active' | jq -r \
  '.data.activeTargets[] | "\(.labels.job)\t\(.health)"' | sort -u
```

Useful queries:

```promql
up
rate(node_cpu_seconds_total{mode!="idle"}[5m])
kube_pod_status_phase{namespace="workload"}
sum by (pod) (kube_pod_container_status_restarts_total{namespace="workload"})
nginx_http_requests_total
stackdriver_gce_instance_compute_googleapis_com_instance_cpu_utilization
```

Grafana:

```bash
make grafana           # http://localhost:3000
kubectl -n monitoring get secret grafana-admin-credentials \
  -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

Log in as `admin`. The Prometheus data source is already the default, an
Elasticsearch data source pointing at `logstash-k8s-*` is also provisioned,
and the Kubernetes/Node dashboards are pre-loaded under the **Observability**
folder.

---

## 5. Promotion to real GCP

Nothing about the module graph changes. `environments/gcp/main.tf` calls the
same `../../stack` module with the same argument names; only the provider
endpoints, the backend and the sizing differ.

### 5.1 Authenticate

```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project MY-PROJECT-ID
```

In CI, use Workload Identity Federation rather than a downloaded key file.

### 5.2 Create the state bucket (once, out of band)

A backend cannot create the bucket it stores state in:

```bash
export TF_PROJECT=MY-PROJECT-ID
export TF_REGION=us-central1
export TF_BUCKET=obs-tfstate-$TF_PROJECT

gsutil mb -p $TF_PROJECT -l $TF_REGION gs://$TF_BUCKET
gsutil versioning set on gs://$TF_BUCKET
```

GCS backend locking is automatic - it writes a `.tflock` object and relies on
object generation preconditions. There is no DynamoDB equivalent to set up.

### 5.3 Fill in the variables

```bash
cd terraform/environments/gcp
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars        # at minimum: project_id
```

### 5.4 Initialise against the remote backend

```bash
terraform init \
  -backend-config="bucket=$TF_BUCKET" \
  -backend-config="prefix=observability/gcp"
```

### 5.5 Plan, then apply

```bash
make gcp-plan
make gcp-apply
```

Budget 15-25 minutes: GKE cluster creation dominates.

### 5.6 Get credentials and bootstrap GitOps on GKE

```bash
make gcp-kubeconfig
```

Set your real project ID **once** (the GKE manifests ship with the `obs-local` placeholder):

```bash
sed -i 's/obs-local/YOUR_PROJECT_ID/g' gitops/manifests/gcp-exporter/gke/gcp-exporter.yaml gitops/values/kube-prometheus-stack/values-gke.yaml
```

Then bootstrap with the cloud Terraform state, seal the GKE secrets, push, and let Argo CD sync with `values-gke.yaml`:

```bash
ansible-playbook -i ansible/inventory/hosts.ini ansible/playbook.yml \
  -e kubeconfig_path=$HOME/.kube/config \
  -e is_emulated=false \
  -e terraform_env_dir=$PWD/terraform/environments/gcp
make seal GITOPS_ENV=gke
git add gitops && git commit -m "chore: gke project id and sealed secrets" && git push
make gitops-wait KUBECONFIG_FILE=$HOME/.kube/config
```

`is_emulated=false` (also read from Terraform's `emulated` output) makes the root app
use `values-gke.yaml`: three Elasticsearch replicas, hard anti-affinity, TLS between ELK
components, Workload Identity on the exporter service account, Alertmanager enabled,
longer retention and larger volumes.

Deploy the workload and verify:

```bash
kubectl apply -f workloads/test-app.yaml
SKIP_EMULATOR=1 ./scripts/smoke-test.sh
```

### 5.7 Confirm Workload Identity actually works

This is the one thing that cannot be rehearsed locally, so check it
explicitly:

```bash
kubectl -n monitoring get sa gcp-exporter-sa -o yaml | grep iam.gke.io

kubectl -n monitoring exec deploy/gcp-stackdriver-exporter -- \
  curl -s -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/email"
```

The second command must print `obs-gcp-exporter-sa@PROJECT.iam.gserviceaccount.com`.
If it prints the node service account instead, the annotation or the
`roles/iam.workloadIdentityUser` binding is wrong.

### 5.8 Expose the UIs

Port-forwarding is fine for a smoke test, not for daily use. For real access,
put Kibana and Grafana behind an Ingress with Google-managed certificates and
IAP, or behind your existing internal load balancer. Neither UI should be
reachable from the public internet with only a password in front of it.

---

## 6. Repository layout

```
centralized-observability-platform/
├── README.md                      this file
├── Makefile                       every workflow, local and cloud
├── docker-compose.yml             floci-gcp emulator + docker.sock mount
├── .gitignore                     state, kubeconfigs, secrets, plaintext guards
├── scripts/
│   ├── seal-secrets.sh            plaintext -> SealedSecrets via kubeseal
│   ├── wait-for-emulator.sh       health gate + socket passthrough check
│   └── smoke-test.sh              end-to-end verification of both pipelines
├── terraform/
│   ├── modules/
│   │   ├── vpc/                   network, subnet, secondary ranges, firewall
│   │   ├── iam/                   two service accounts + Workload Identity
│   │   └── gke/                   cluster, node pool, kubeconfig output
│   ├── stack/                     the single composition root
│   └── environments/
│       ├── local/                 emulator endpoints, local state
│       └── gcp/                   ADC, GCS backend, tfvars example
├── ansible/                       GitOps BOOTSTRAP only
│   ├── ansible.cfg
│   ├── requirements.yml           kubernetes.core
│   ├── inventory/hosts.ini        localhost; the cluster is reached via API
│   ├── group_vars/all.yml         bootstrap vars (+ legacy, unused triage vars)
│   ├── playbook.yml               argocd ns, Argo CD core, Sealed Secrets, default AppProject, root app
│   └── templates/                 triage-*.yml.j2 (legacy, superseded by gitops/manifests/triage/; safe to delete)
├── gitops/                        everything Argo CD reconciles
│   ├── root-app.yaml              App-of-Apps root
│   ├── apps/                      Helm chart whose templates are the child Applications
│   ├── values/<component>/        values-local.yaml / values-gke.yaml
│   ├── manifests/                 platform-base + gcp-exporter (per env), kibana, triage (env-independent)
│   ├── secrets/<env>/             SealedSecrets (encrypted, safe to commit)
│   └── hooks/smoke-test-job.yaml  PostSync smoke test
├── agents/                        Layer E source: mcp-servers/, triage-agent/, eval/ (see agents/README.md)
├── docs/                          DEMO_DEFENSE_RUNBOOK.md, images/
├── .github/workflows/
│   ├── gitops-ci.yml              yamllint, shellcheck, helm lint, kubeconform, Trivy config scan
│   └── triage-images.yml          build linux/amd64, Trivy CVE gate, push GHCR, auto-bump GitOps tags
└── workloads/
    ├── test-app.yaml              nginx + exporter sidecar + load gen + logger
    └── vprofile.yaml              5-tier VProfile workload (feat/vprofile-k8s-observability)
```

---

## 7. Configuration reference

Platform tunables live in `gitops/values/<component>/values-<env>.yaml`
(`local` for k3s, `gke` for GKE). Ansible only keeps bootstrap settings in
`ansible/group_vars/all.yml` (`kubeconfig_path`, `terraform_*`, `is_emulated`).
The highest-value knobs:

| Where | Setting | Meaning |
|---|---|---|
| `gitops/root-app.yaml` | `env` parameter | `local` or `gke`; selects the values files (set by the playbook from `is_emulated`) |
| `gitops/apps/values.yaml` | `elasticStackVersion` | `8.5.1`, Elastic chart **and** image version |
| `gitops/apps/values.yaml` | `kubePrometheusStackVersion` | `65.5.1`, pinned deliberately |
| `values-<env>.yaml` (kps) | `scrapeInterval` | Global scrape interval (`15s`) |
| `values-<env>.yaml` (logstash) | index pattern | Daily index `logstash-k8s-YYYY.MM.dd` |
| `manifests/gcp-exporter/<env>` | metric prefixes | **Main cost driver.** Each prefix is one Monitoring API call per scrape |
| `make` | `GITOPS_ENV`, `GITOPS_APPS`, `GITOPS_WAIT_TIMEOUT` | Environment, expected app count and wait budget for `gitops-wait` |
| `gitops/root-app.yaml`, `gitops/apps/values.yaml` | `targetRevision` | Git branch Argo CD tracks; change to `main` after merging |

### Why the GCP exporter scrapes every 5 minutes, not 15 seconds

Cloud Monitoring publishes most series at one-minute granularity at best, with
a three to four minute ingestion delay. Scraping every 15 seconds would
multiply the API bill without producing a single new data point. The 15-second
requirement applies to the in-cluster exporters, where it buys real
resolution.

### Secrets

No plaintext credentials live in git. Secrets are encrypted with
[Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets) by
`scripts/seal-secrets.sh <env>` (see [section 11](#11-gitops-architecture-sealed-secrets--ci)).
If you ever committed the old development passwords, rotate them: they remain in git history.

---

## 8. Troubleshooting

**`make up` fails the socket check**
The compose file must mount `/var/run/docker.sock`. On Docker Desktop, confirm
the socket path under Settings and that your user can reach it
(`docker ps` without `sudo`).

**Terraform: `Error: Provider produced inconsistent result`**
Almost always parallelism. Re-run with `-parallelism=1`. The Makefile targets
already do this; a hand-typed `terraform apply` will not.

**`kubectl` cannot reach the cluster after `make kubeconfig`**
Check the k3s container is actually up (`docker ps --filter name=obs-`) and
that port 6443 is published. `docker logs floci-gcp` shows the cluster-create
call and what it did with the Docker API.

**Elasticsearch pod in `CrashLoopBackOff` with `max virtual memory areas too low`**
`vm.max_map_count` is below 262144. The chart's `sysctlInitContainer` handles
this on GKE. On Docker Desktop, raise it on the host:
`sudo sysctl -w vm.max_map_count=262144`.

**Pods `Pending` with `Insufficient cpu` or `Insufficient memory`**
The whole stack does not fit in a small Docker VM. Give Docker at least 8 GB
and 4 CPUs, or reduce the resource requests in `gitops/values/<component>/values-local.yaml`.

**Elasticsearch has no `logstash-k8s-*` index**
Work backwards along the pipeline:

```bash
kubectl -n logging logs ds/filebeat --tail=50        # is it harvesting?
kubectl -n logging logs sts/logstash --tail=50    # grok failures? (check `kubectl -n logging get sts,deploy` if the name differs)
kubectl -n workload logs deploy/nginx-demo -c nginx  # is anything being logged?
```

A `_grokparsefailure` tag on documents means the access log format and the
Grok pattern have diverged. They are cross-referenced in `workloads/test-app.yaml`
and `gitops/values/logstash/values-<env>.yaml`; change both together.

**Prometheus shows the GCP exporter as `DOWN`**
Locally this is expected to carry no real data - floci-gcp emulates the
Monitoring API surface but holds no time series. On real GCP, check the
Workload Identity chain in section 5.7.

**`Failed to import the required Python library (kubernetes)`**
`pip install kubernetes` into the *same* interpreter Ansible uses:
`ansible --version` prints it on the `python version` line.

---

## 9. Teardown

Local:

```bash
make local-destroy     # terraform destroy -parallelism=1
make nuke              # stop the emulator, remove its state and k3s sidecars
# or both at once:
make clean
```

Cloud:

```bash
# deletion_protection defaults to true in terraform.tfvars.example;
# set it to false and apply before destroying.
make gcp-destroy
```

The GCS state bucket and anything in it are deliberately **not** destroyed by
Terraform. Remove it by hand when you are certain:

```bash
gsutil -m rm -r gs://$TF_BUCKET


```

---

## 10. Layer E — Read-Only SRE Alert-Triage Agent

Layer E is an autonomous, strictly **read-only** SRE triage service, deployed by Argo CD (app `triage-agent`, sync
wave 7, manifests in [`gitops/manifests/triage/`](gitops/manifests/triage/)). When an alert fires, the agent
correlates live metrics (Prometheus), structured logs (Elasticsearch) and cluster state/events (Kubernetes) through
three isolated **MCP** servers, then outputs a structured `TriageNote` (summary, evidence, likely cause, confidence,
safe suggested `kubectl` commands). It never mutates the cluster and never reads Secrets. Full detail:
[`agents/README.md`](agents/README.md).

### 10.1 Architecture & pipeline
- **Webhook & queue (`POST /alert`, port 8080):** `firing` alerts are de-duplicated per `fingerprint`
  (`TRIAGE_COOLDOWN_MINUTES=10`) and processed sequentially through an `asyncio.Queue`. `GET /triage/{fingerprint}`
  returns the stored report, `GET /healthz` probes the 3 MCP servers, `GET /metrics` exposes Prometheus counters.
- **3 read-only MCP servers** (shared GHCR image `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>`, three Deployments):
  - `prometheus-mcp` (`:8001`): `query`, `query_range`, `get_alerts` (query <= 500 chars, range <= 120 min, <= 25 series).
  - `elasticsearch-mcp` (`:8002`): `search_logs`, pinned to `logstash-k8s-*`, namespaces limited to `workload,monitoring`
    (`TRIAGE_ALLOWED_NAMESPACES`), <= 60 min, <= 50 hits. Authenticates with HTTP Basic Auth from `triage-es-credentials`.
  - `kubernetes-mcp` (`:8003`): `get_pod`, `describe_pod`, `list_events`, `get_pod_logs` (<= 50 lines / 4 KB), `get_workload_status`;
    namespaces limited to `workload,monitoring,logging`.
- **LLM:** OpenAI Agents SDK against `https://generativelanguage.googleapis.com/v1beta/openai/`, model
  `gemini-3.5-flash-lite`, key from `triage-llm-credentials` (`api_key` -> `TRIAGE_LLM_API_KEY`). An `httpx` request hook injects
  `thought_signature` on assistant `tool_calls` so Gemini 3.x multi-turn tool loops work.
- **Outputs:** `<fingerprint>.json` / `.md` on PVC `triage-reports-pvc` (`/data/triage`); JSON audit lines (tool name, call index,
  result bytes, SHA-256, never result bodies) on stdout; `triage_runs_total{alertname,outcome}`, `triage_duration_seconds`,
  `triage_tool_calls_total` on `/metrics`, scraped through a `ServiceMonitor`.
- **Alert source:** Alertmanager routes `severity=~"warning|critical"` to `http://triage-agent.triage.svc.cluster.local:8080/alert`
  (configured in `gitops/values/kube-prometheus-stack/values-{local,gke}.yaml`). **Alertmanager is disabled locally**
  (`values-local.yaml`), so locally alerts are injected with `POST /alert` (this is what `make triage-eval` does).

### 10.2 Security & RBAC (read-only invariant)
- `ClusterRole/obs-triage-reader`: `get/list/watch` on `pods, pods/log, events, services, namespaces` and
  `deployments, replicasets, statefulsets, daemonsets`. **No `secrets`, no `configmaps`, no mutating verbs.**
- It is bound (`obs-triage-reader-binding`) only to ServiceAccount `kubernetes-mcp`. `triage-agent`, `prometheus-mcp` and
  `elasticsearch-mcp` have `automountServiceAccountToken: false` (no API token at all).
- Namespace allowlists are enforced in MCP server code, not just prompts; `kube-system` is rejected.
- LLM key and ES password exist only as SealedSecrets in git (`triage-llm-credentials`, `triage-es-credentials`).
- `make smoke` (section 4.1) asserts: all 4 deployments ready, `kubernetes-mcp` can get pods, cannot get secrets, cannot delete pods,
  `/healthz` ok, `/metrics` has `triage_runs_total`.

### 10.3 Deploy & evaluate

Images are built, Trivy-scanned, published to GHCR (`ghcr.io/zeyad200445/obs-{mcp-servers,triage-agent}:sha-<7>`),
and pinned in `gitops/manifests/triage/` automatically by `.github/workflows/triage-images.yml`.

```bash
export KUBECONFIG=$PWD/.floci/kubeconfig
# 1. secrets: seal with the LLM key, commit, push (Argo CD decrypts into ns triage)
ELASTIC_PASSWORD=... GRAFANA_ADMIN_PASSWORD=... KIBANA_ENCRYPTION_KEY=<existing> GEMINI_API_KEY=... make seal
git add gitops/secrets && git commit -m "chore(secrets): seal" && git push
# 2. sync through GitOps (pulls immutable GHCR images automatically on k3s & GKE)
make triage-deploy          # refreshes root + triage-agent; expect 4 pods 1/1 Running in ns triage
make gitops-wait            # 10 apps Synced + Healthy
# 3. evaluate
make triage-logs            # audit log (tool_start / tool_end / triage_complete)
make triage-eval            # 4 fault injections; expect "Evaluation Hit Rate: 4 / 4"
# Optional local-only fallback when testing uncommitted changes under agents/:
# make triage-build
```

`make triage-eval` needs the eval virtualenv `agents/.venv` (`pip install -r agents/triage-agent/requirements.txt httpx`).

---

## 11. GitOps architecture, Sealed Secrets & CI

```mermaid
flowchart LR
  TF[Terraform<br/>VPC, IAM, GKE or floci k3s] --> AN[Ansible bootstrap<br/>make deploy]
  AN --> ARGO[Argo CD core]
  AN --> SS[Sealed Secrets controller]
  AN --> ROOT[root-app.yaml]
  ROOT --> W0[wave 0 platform-base<br/>namespaces incl. triage, RBAC, 7 SealedSecrets]
  W0 --> W1[wave 1 Elasticsearch] --> W2[wave 2 Logstash] --> W3[wave 3 Filebeat, Kibana]
  W3 --> W4[wave 4 kube-prometheus-stack] --> W5[wave 5 gcp-exporter] --> W6[wave 6 smoke-test<br/>PostSync Job] --> W7[wave 7 triage-agent]
```

**Flow:** Terraform owns infrastructure. Ansible installs Argo CD core (no Dex, no UI, small enough for a 16 GB laptop),
the Sealed Secrets controller (upstream `controller.yaml`, deployment `sealed-secrets-controller` in `kube-system`), the
`default` AppProject and the root app. From then on git is the source of truth and every app uses
`syncPolicy.automated` with `selfHeal: true` and `prune: true`. Manually scaling `logstash` to 0 is reverted by Argo CD.

**Sealed Secrets workflow:**

```bash
export ELASTIC_PASSWORD=... GRAFANA_ADMIN_PASSWORD=... GEMINI_API_KEY=...   # KIBANA_ENCRYPTION_KEY optional
make seal GITOPS_ENV=local        # == scripts/seal-secrets.sh local, needs kubeseal + a running controller
git add gitops/secrets && git commit -m "chore(secrets): seal" && git push
```

The script pipes plaintext straight into `kubeseal` (never to disk) and writes seven encrypted manifests to
`gitops/secrets/<env>/`. Back up the controller key; losing it (or recreating the cluster) makes every
SealedSecret undecryptable and requires re-sealing. `gitops/secrets/**/*.plain*` and `*.key` are git-ignored as guards.

**CI & Container CI-to-GitOps Pipeline:**
- **GitOps Validation (`.github/workflows/gitops-ci.yml`):** runs on PRs touching `gitops/`, `ansible/`, or `scripts/seal-secrets.sh` — `yamllint`, `shellcheck`, `helm lint` + `helm template | kubeconform` for both `local` and `gke`, and a Trivy config scan of `gitops/`.
- **Container CI-to-GitOps (`.github/workflows/triage-images.yml`):** triggers on pushes to `main` / `feat/gitops-argocd` touching `agents/**` (and `workflow_dispatch`):
  1. Builds `obs-mcp-servers` and `obs-triage-agent` (`linux/amd64`) locally in the runner (`load: true`).
  2. Scans both built images with **Trivy**, failing the pipeline on any fixable `CRITICAL` CVE (`ignore-unfixed: true`).
  3. Logs into **GHCR** (`ghcr.io`) via `GITHUB_TOKEN` and pushes immutable `:sha-<7chars>` and `:latest` tags (`ghcr.io/zeyad200445/obs-mcp-servers`, `ghcr.io/zeyad200445/obs-triage-agent`).
  4. Automatically updates `gitops/manifests/triage/{mcp-servers,triage-agent}.yaml` to the new `:sha-<7chars>` tags (with `imagePullPolicy: IfNotPresent`) and commits back to the branch with `[skip ci]`, closing the loop for Argo CD to roll out.

**Day-2 targets:** `make gitops-status`, `make gitops-sync` (hard refresh), `make gitops-wait` (needs 10 apps Synced + Healthy).
The PostSync smoke test is the wave-6 `smoke-test` app; `./scripts/smoke-test.sh` (`make smoke`) is the full end-to-end check
with traffic generation. Layer E is fully GitOps-managed; the legacy `ansible/templates/triage-*.yml.j2` files are unused.

---

## 12. Verified baseline & local-vs-GKE differences

**Verified on the local `floci-gcp` + `k3s` cluster (`main`):**

| Check | Result |
|---|---|
| `make gitops-wait` | **10 / 10** Argo CD apps `Synced` + `Healthy` |
| `make smoke` | **39 passed, 0 failed** |
| Argo CD self-heal | scaling `logstash` to 0 is reverted to 1/1 automatically |
| Container CI-to-GitOps | `triage-images.yml` built, Trivy-scanned, pushed GHCR `:sha-<7>`, and auto-bumped `gitops/manifests/triage/` |
| `make triage-eval` | **4 / 4** (CrashLoopBackOff, ImagePullBackOff, OOMKilled, ReadinessProbe) |
| Read-only RBAC | `kubernetes-mcp` can get/list pods; no secrets/configmaps; no delete/patch |

Live GKE verification is tracked in Proposal 2 (see the [Live GKE Verification Screenshots](#live-gke-verification-screenshots-proposal-2) section).

| Topic | Local (`values-local.yaml`, k3s) | GKE (`values-gke.yaml`) |
|---|---|---|
| Elasticsearch transport | `http://` (security on, TLS off) | `https://` (TLS between ELK components) |
| Elasticsearch replicas / storage | 1 node, `local-path` | 3 replicas, anti-affinity, `standard-rwo` |
| Alertmanager | **disabled** (alerts injected via `POST /alert`) | enabled, webhook to `triage-agent:8080/alert` |
| Project ID | `obs-local` | replace once with `sed` (section 5.6) |
| Workload Identity | n/a (emulator) | on the exporter service account |
| `platform-base` quotas | small | larger (`manifests/platform-base/gke`) |
| Triage images & manifests | GHCR immutable `:sha-<7>` (`http://elasticsearch-master.logging.svc:9200`) | Same GHCR immutable `:sha-<7>` images; update `ELASTICSEARCH_URL` to `https://` for TLS on GKE |

Known caveats: `make triage-build` is an optional local-only dev fallback (not required when pulling from GHCR);
resealing without supplying the previous `KIBANA_ENCRYPTION_KEY` rotates it.
