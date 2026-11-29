# Centralized Observability Platform

A Kubernetes-native logging and metrics platform for Google Cloud, built the
"local first, cloud second" way: the entire Terraform and Ansible codebase is
exercised against the `floci-gcp` emulator on a laptop before a single
billable GCP resource is created, then promoted to real GKE by switching one
directory.

Any workload scheduled into the cluster has its logs shipped, Grok-parsed and
indexed into Elasticsearch automatically, and its node, cluster and cloud
metrics scraped into Prometheus and graphed in Grafana. No application code
changes are required.

---

## Table of contents

1. [What gets built](#1-what-gets-built)
2. [Prerequisites](#2-prerequisites)
3. [Local run, step by step](#3-local-run-step-by-step)
4. [Verifying both pipelines](#4-verifying-both-pipelines)
5. [Promotion to real GCP](#5-promotion-to-real-gcp)
6. [Repository layout](#6-repository-layout)
7. [Configuration reference](#7-configuration-reference)
8. [Troubleshooting](#8-troubleshooting)
9. [Teardown](#9-teardown)
10. [Layer E — Read-Only SRE Alert-Triage Agent](#10-layer-e--read-only-sre-alert-triage-agent)
11. [GitOps architecture, Sealed Secrets & CI](#11-gitops-architecture-sealed-secrets--ci)

---

## Architecture & Live Proof

### Platform Architecture (ELK + Prometheus/Grafana + VProfile)
![GKE ELK and Prometheus Monitoring Architecture](docs/images/architecture.png)

### Authentication, RBAC & Workload Identity Flow
![GKE Observability Authentication and Permissions Flow](docs/images/auth-rbac-flow.png)

### End-to-End Verification Screenshots
| Automated Smoke Test (`smoke-test.sh`) | Kibana Discover (Parsed Logs) | Grafana Dashboards |
| :---: | :---: | :---: |
| ![Smoke Test](docs/images/smoke-test.png) | ![Kibana](docs/images/kibana-logs.png) | ![Grafana](docs/images/grafana-dashboard.png) |

---

## 1. What gets built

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

### Layer B - GitOps (Ansible bootstrap + Argo CD)

Ansible is now only a **bootstrap**: it installs Argo CD core (no Dex, no UI),
the Sealed Secrets controller and one Root Application. Argo CD then reconciles
everything under [`gitops/`](gitops/) (App-of-Apps): namespaces, RBAC,
SealedSecrets, Elasticsearch, Logstash, Kibana, Filebeat, kube-prometheus-stack,
the GCP exporter and a PostSync smoke test. See [section 11](#11-gitops-architecture-sealed-secrets--ci).

### Layer C - logging pipeline (`logging` namespace)

```
nginx pod stdout
  -> containerd writes /var/log/pods/**.log  (symlinked from /var/log/containers)
     -> Filebeat DaemonSet  (hostPath read-only, adds Kubernetes metadata)
        -> Logstash :5044   (beats input -> grok filter -> elasticsearch output)
           -> Elasticsearch :9200  (StatefulSet + PVC, index logstash-k8s-YYYY.MM.dd)
              -> Kibana :5601
```

Grok turns one opaque line into `timestamp`, `client_ip`, `http_method`,
`request_path`, `http_status`, `bytes_sent`, `log_level` and `raw_message`.

### Layer D - metrics pipeline (`monitoring` namespace)

```
node /proc,/sys  -> Node Exporter DaemonSet :9100         --.
Kubernetes API   -> Kube State Metrics Deployment :8080   --+-> Prometheus :9090 -> Grafana :3000
Cloud Monitoring -> GCP Stackdriver Exporter :9255        --'   (StatefulSet + PVC, 15s scrape)
```

### Layer E - Read-Only SRE Alert-Triage Agent (`triage` namespace, feature-flagged)

Alertmanager Webhook -> `triage-agent` (FastAPI `:8080`, OpenAI Agents SDK + `gemini-3.5-flash-lite`) -> 3 read-only MCP servers (`prometheus-mcp:8001`, `elasticsearch-mcp:8002`, `kubernetes-mcp:8003`) -> PVC reports (`/data/triage`) + Prometheus `/metrics`. Off by default (`triage_agent_enabled: false`).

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

`make seal` runs `scripts/seal-secrets.sh local`; it reads `ELASTIC_PASSWORD`
and `GRAFANA_ADMIN_PASSWORD` from the environment (or prompts) and needs
`kubeseal`. First sync takes 10-20 minutes, almost all of it pulling images.

Change the platform by changing `gitops/` in git, never with `kubectl`
(`selfHeal: true` reverts manual changes). To inspect what Helm renders:

```bash
helm template kibana elastic/kibana --version 8.5.1 -f gitops/values/kibana/values-local.yaml
```

### 3.6 Deploy the test workload

```bash
make workload
```

Starts `nginx-demo` (2 replicas, with a Prometheus exporter sidecar), a
`load-generator` producing a steady 200/404/500 mix, and an `app-logger`
emitting levelled application logs including a multi-line stack trace.

### 3.7 Full bring-up in one command

```bash
make all
```

Runs `gitops-secrets-check -> up -> local-apply -> kubeconfig -> deploy -> gitops-wait -> workload -> smoke`.
SealedSecrets must already be committed for the target environment (`gitops-secrets-check` fails fast with instructions otherwise), because Argo CD cannot bring up Elasticsearch without them.

---

## 4. Verifying both pipelines

### 4.1 Automated

```bash
make smoke
```

`scripts/smoke-test.sh` checks the emulator health endpoint and the socket
mount, that nodes are `Ready`, that every pod in `logging`, `monitoring` and
`workload` is `Running` with all containers ready, drives real HTTP 200 and
404 requests through nginx, waits for propagation, then queries Elasticsearch
for documents with parsed `http_status`, `client_ip` and `request_path`
fields, and finally asks Prometheus whether the three exporters are `UP`.

Exit code `0` means both pipelines are live end to end.

> **Multi-Tier Workload Verification (`VProfile`):** On the `feat/vprofile-k8s-observability` branch, `scripts/smoke-test.sh` also validates the full 5-tier **VProfile** application (`vproweb`, `vproapp`, `vprodb`, `vprocache01`, `vpromq01`) by generating live HTTP 200/404 traffic, verifying Logstash Grok parsing (`client_ip`, `http_method`, `request_path`, `http_status`, `bytes_sent`) and Kubernetes metadata enrichment in Elasticsearch, and running PromQL queries against Prometheus targets.

### 4.2 By hand - logging

```bash
export KUBECONFIG=$PWD/.floci/kubeconfig

# Elasticsearch
kubectl -n logging port-forward svc/elasticsearch-master 9200:9200 &
ES_PW=$(kubectl -n logging get secret elastic-credentials -o jsonpath='{.data.password}' | base64 -d)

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
│   ├── group_vars/all.yml         bootstrap vars (+ legacy triage vars, pending migration)
│   ├── playbook.yml               argocd ns, Argo CD core, Sealed Secrets, default AppProject, root app
│   └── templates/                 triage-*.yml.j2 only (legacy, pending Layer E migration)
├── gitops/                        everything Argo CD reconciles
│   ├── root-app.yaml              App-of-Apps root
│   ├── apps/                      Helm chart whose templates are the child Applications
│   ├── values/<component>/        values-local.yaml / values-gke.yaml
│   ├── manifests/                 platform-base (ns, RBAC) and gcp-exporter, per env
│   ├── secrets/<env>/             SealedSecrets (encrypted, safe to commit)
│   └── hooks/smoke-test-job.yaml  PostSync smoke test
├── .github/workflows/gitops-ci.yml  yamllint, shellcheck, helm lint, kubeconform, Trivy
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
and 4 CPUs, or reduce the resource requests in `group_vars/all.yml`.

**Elasticsearch has no `logstash-k8s-*` index**
Work backwards along the pipeline:

```bash
kubectl -n logging logs ds/filebeat --tail=50        # is it harvesting?
kubectl -n logging logs deploy/logstash --tail=50    # grok failures?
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

Layer E adds an autonomous, strictly **read-only** SRE triage service on top of the observability stack. When Alertmanager fires an alert, the agent correlates live metrics (Prometheus), structured logs (Elasticsearch), and cluster state/events (Kubernetes) through three isolated **MCP** servers, then outputs a structured `TriageNote` with evidence, root cause, confidence level, and safe read-only `kubectl` commands.

### 10.1 Architecture & Pipeline
- **Webhook & Queue (`POST /alert`):** Deduplicates firing alerts per `fingerprint` (`TRIAGE_COOLDOWN_MINUTES=10`) and processes them sequentially via `asyncio.Queue`.
- **3 Read-Only MCP Servers:**
  - `prometheus-mcp` (`:8001`): `query`, `query_range`, `get_alerts` (bounded to 500-char PromQL, 120m window, 25 series).
  - `elasticsearch-mcp` (`:8002`): `search_logs` restricted to `logstash-k8s-*` and allowed namespaces (`workload`, `monitoring`).
  - `kubernetes-mcp` (`:8003`): `get_workload_status`, `describe_pod`, `get_pod_logs` (4KB cap), `list_events`.
- **Gemini 3.x Compatibility Hook:** An `httpx` request hook in `agents/triage-agent/app/agent.py` injects `extra_content.google.thought_signature = "skip_thought_signature_validator"` on assistant `tool_calls` so OpenAI Agents SDK multi-turn tool loops work seamlessly with Gemini 3.x.
- **Outputs & Self-Metrics:** Writes `<fingerprint>.json` and `<fingerprint>.md` to a PVC (`/data/triage`), logs JSON audit summaries with SHA-256 hashes to `stdout`, and exposes `triage_runs_total`, `triage_duration_seconds`, and `triage_tool_calls_total` on `/metrics` via `ServiceMonitor`.

### 10.2 Security & RBAC
- **Feature-Flagged:** `triage_agent_enabled: false` by default in `ansible/group_vars/all.yml`.
- **Least-Privilege RBAC:** `triage-agent`, `prometheus-mcp`, and `elasticsearch-mcp` set `automountServiceAccountToken: false`. Only `kubernetes-mcp` mounts a token bound to `ClusterRole/obs-triage-reader` (`get`/`list`/`watch` on pods, logs, events, services, and controllers — **no** `secrets`, **no** `configmaps`, **no** mutating verbs). `kube-system` is blocked at the MCP layer.
- **Automated Verification:** Section 7 of `scripts/smoke-test.sh` verifies all 4 deployments, `/healthz`, `/metrics`, and `kubectl auth can-i` RBAC denials.

### 10.3 Build, Deploy & Evaluate

```bash
export GEMINI_API_KEY="your-api-key"
make triage-build    # Build MCP & Agent images and import into k3s
make triage-deploy   # Deploy Layer E via Ansible (-e triage_agent_enabled=true)
make triage-logs     # Tail live JSON audit logs
make triage-eval     # Run 4-fault injection evaluation harness

### Layer E — Live Local Verification & Multi-Namespace Scope
- **Multi-Namespace Read-Only Visibility:** The `kubernetes-mcp` server (`ClusterRole/obs-triage-reader`) inspects workloads, events, and pod statuses across all platform namespaces (`workload`, `logging`, `monitoring`, `triage`), while strictly denying access to `secrets`, `configmaps`, `kube-system`, and all mutating verbs.
- **Verified Locally (`floci-gcp` + `k3s`):** Deployed end-to-end via `make triage-build && make triage-deploy` and validated against live firing alerts from `Alertmanager` (e.g., `PrometheusOperatorRejectedResources` triaged in **11.31s / 5 tool calls** with `medium` confidence and safe `kubectl` commands; `Watchdog` triaged in **9.93s / 1 tool call** with `high` confidence), persisting structured `TriageNote` reports (`.md` & `.json`) to `/data/triage`.

---

## 11. GitOps architecture, Sealed Secrets & CI

```mermaid
flowchart LR
  TF[Terraform<br/>VPC, IAM, GKE or floci k3s] --> AN[Ansible bootstrap<br/>make deploy]
  AN --> ARGO[Argo CD core]
  AN --> SS[Sealed Secrets controller]
  AN --> ROOT[root-app.yaml]
  ROOT --> W0[wave 0 platform-base<br/>namespaces, RBAC, SealedSecrets]
  W0 --> W1[wave 1 Elasticsearch] --> W2[wave 2 Logstash] --> W3[wave 3 Filebeat, Kibana]
  W3 --> W4[wave 4 kube-prometheus-stack] --> W5[wave 5 gcp-exporter] --> W6[wave 6 smoke-test<br/>PostSync Job]
```

**Flow:** Terraform stays untouched and owns infrastructure. Ansible installs Argo CD core (no Dex, no UI,
small enough for a 16GB laptop), the Sealed Secrets controller (upstream `controller.yaml`), the `default`
AppProject and the root app. From then on git is the source of truth and every app uses
`syncPolicy.automated` with `selfHeal: true` and `prune: true`.

**Sealed Secrets workflow:**

```bash
export ELASTIC_PASSWORD=... GRAFANA_ADMIN_PASSWORD=...
make seal GITOPS_ENV=local        # == scripts/seal-secrets.sh local, needs kubeseal + a running controller
git add gitops/secrets && git commit -m "chore(secrets): seal" && git push
```

The script pipes plaintext straight into `kubeseal` (never to disk) and writes five encrypted manifests to
`gitops/secrets/<env>/`. Back up the controller key; losing it makes every SealedSecret undecryptable.
`gitops/secrets/**/*.plain*` and `*.key` are git-ignored as guards.

**CI** (`.github/workflows/gitops-ci.yml`, on pull requests touching `gitops/`, `ansible/` or the seal script):
`yamllint`, `shellcheck` on `scripts/seal-secrets.sh`, `helm lint` plus `helm template | kubeconform` for
both environments (including the upstream charts with our values), and a Trivy config scan of `gitops/`.
Tool and action versions are pinned.

**Day-2 targets:** `make gitops-status`, `make gitops-sync` (hard refresh), `make gitops-wait`.
The PostSync smoke test is wired as the wave-6 `smoke-test` app; `./scripts/smoke-test.sh` remains the full
end-to-end check with traffic generation.

**Next step (tracked): Layer E / Triage GitOps migration.** The triage agent is not deployed by Ansible any
more; `make triage-deploy` exits with a notice. Moving it into `gitops/` (manifests, `triage` namespace and the
`triage-llm-credentials` / `triage-es-credentials` SealedSecrets) is the next planned change. The legacy
`ansible/templates/triage-*.yml.j2` files and matching vars are kept for that migration.
