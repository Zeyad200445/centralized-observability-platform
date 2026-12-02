# Demo & Defense Runbook

Every entry uses the same 4-part structure: **(1) Proves / Examiner question → (2) Command → (3) Under the hood → (4) Expected output.**
All commands run from the repo root. Facts here come from `Makefile`, `scripts/`, `gitops/`, `agents/`, `terraform/`.

> Expected outputs are what the code produces (names, fields, PASS/FAIL strings). Exact numbers (ages, hashes, durations) will differ on your machine.

## Contents
0. [Pre-flight & UI cheat sheet](#0-pre-flight--ui-cheat-sheet)
1. [Layer A: Infrastructure](#1-layer-a--infrastructure-floci-gcp-k3s-terraform)
2. [GitOps & Security](#2-gitops--security-argo-cd--sealedsecrets)
3. [Layers B & C: Logging](#3-layers-b--c--logging-pipeline)
4. [Layer D: Metrics](#4-layer-d--metrics--monitoring)
5. [Layer E: AI triage agent](#5-layer-e--ai-alert-triage-agent--mcp-servers)
6. [Teardown / reset](#6-teardown--reset)
7. [Architecture one-liner & cheat answers](#7-one-minute-architecture-answer)

---

## 0. Pre-Flight & UI Cheat Sheet

### 0.1 Set kubeconfig and check the node
1. **Proves:** *"Is there a real Kubernetes cluster behind this?"*
2. **Command:**
```bash
export KUBECONFIG=$PWD/.floci/kubeconfig
kubectl get nodes -o wide
kubectl get ns
```
3. **Under the hood:** `.floci/kubeconfig` is written by `make kubeconfig` (`terraform output -raw kubeconfig`). It points at the k3s API server (host port 6443, published by the `floci-gcp` container). Terraform asked the emulator to create a "GKE" cluster, which spawned a real `rancher/k3s` container.
4. **Expected:** one node with `STATUS Ready`. Namespaces include `argocd logging monitoring workload triage kube-system`.

### 0.2 UI / endpoint table
Run each port-forward in its own terminal (they block). There is **no Argo CD UI**: we install Argo CD *Core* (no `argocd-server`), so Argo CD is observed with `kubectl`.

| UI | Port-forward command | URL | Credentials |
|---|---|---|---|
| Kibana | `make kibana` (= `kubectl -n logging port-forward svc/kibana-kibana 5601:5601`) | http://localhost:5601 | user `elastic`, password below |
| Grafana | `make grafana` (= `svc/kube-prometheus-stack-grafana 3000:80` in `monitoring`) | http://localhost:3000 | user/password below |
| Prometheus | `make prometheus` (= `svc/kube-prometheus-stack-prometheus 9090:9090`) | http://localhost:9090 | none |
| Elasticsearch | `make elasticsearch` (= `svc/elasticsearch-master 9200:9200` in `logging`) | http://localhost:9200 | `elastic` + password below |
| Triage agent | `kubectl -n triage port-forward svc/triage-agent 18080:8080` | http://localhost:18080 | none |
| Argo CD | `kubectl -n argocd get applications` (CLI only) | n/a | n/a |

Retrieve credentials (these Secrets were *decrypted in-cluster from SealedSecrets*):
```bash
# Elasticsearch / Kibana login (user: elastic)
export ES_PW=$(kubectl -n logging get secret elasticsearch-master-credentials -o jsonpath='{.data.password}' | base64 -d); echo "$ES_PW"
# Grafana login
kubectl -n monitoring get secret grafana-admin-credentials -o jsonpath='{.data.admin-user}' | base64 -d; echo
kubectl -n monitoring get secret grafana-admin-credentials -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

---

## 1. Layer A: Infrastructure (floci-gcp, k3s, Terraform)

### 1.1 The local GCP emulator is up
1. **Proves:** *"Where does 'GCP' come from locally?"*
2. **Command:**
```bash
make health
docker ps --filter name=floci-gcp --format '{{.Names}}  {{.Status}}  {{.Ports}}'
docker inspect -f '{{ range .Mounts }}{{ .Source }} {{ end }}' floci-gcp
```
3. **Under the hood:** `docker-compose.yml` runs `floci/floci-gcp` on port 4588 (REST+gRPC). It emulates compute, container/GKE, IAM, storage, monitoring APIs, so the *same Terraform* that targets real GCP runs unchanged. `/var/run/docker.sock` is mounted so the emulator can start real k3s containers.
4. **Expected:** `make health` prints the health JSON from `http://localhost:4588/_floci-gcp/health`. `docker ps` shows `floci-gcp ... 0.0.0.0:4588->4588, 0.0.0.0:6443->6443`. The mount list contains `/var/run/docker.sock`.

### 1.2 GKE is a real k3s container (not a mock)
1. **Proves:** *"Is the cluster real or mocked?"*
2. **Command:**
```bash
docker ps --filter ancestor=rancher/k3s:latest --format '{{.Names}}  {{.Status}}'
kubectl get nodes
```
3. **Under the hood:** `container.googleapis.com clusters.create` made the emulator use the Docker API to start `rancher/k3s`. `make triage-build` later finds this container with the same filter and imports local images into it with `ctr`.
4. **Expected:** one `rancher/k3s` container `Up ...`, node `Ready`.

### 1.3 Terraform state and outputs
1. **Proves:** *"Infrastructure is code, and the state matches what's running."*
2. **Command:**
```bash
make local-output                       # terraform -chdir=terraform/environments/local output
terraform -chdir=terraform/environments/local state list | head -30
terraform -chdir=terraform/environments/local plan -parallelism=1   # (optional) idempotency proof
```
3. **Under the hood:** `terraform/environments/local` composes `terraform/modules/*` (VPC, IAM, GKE, etc.) against the emulator endpoint. `-parallelism=1` is mandatory (see Makefile comment): the project IAM policy is a read-modify-write document, and concurrent writes silently drop bindings. The `kubeconfig` output feeds `make kubeconfig`.
4. **Expected:** outputs include `project_id`, `region`, `cluster_name`, `network_name`, `subnet_name`, `node_service_account_email`, `gcp_exporter_service_account_email`, `workload_identity_member`, `artifacts_bucket`, `kubeconfig` (sensitive), `ansible_facts`. The optional plan ends with `No changes.`

---

## 2. GitOps & Security (Argo CD + SealedSecrets)

Flow to explain: `Terraform` → `make deploy` (Ansible **bootstrap only**: Argo CD Core, Sealed Secrets controller, `default` AppProject, `gitops/root-app.yaml`) → **Argo CD owns everything else from Git**.

### 2.1 Bootstrap objects exist
1. **Proves:** *"What does Ansible still do?"*
2. **Command:**
```bash
kubectl -n argocd get deploy,sts
kubectl -n kube-system get deploy sealed-secrets-controller
kubectl -n argocd get appproject default
```
3. **Under the hood:** `ansible/playbook.yml` installs Argo CD Core `v2.13.3` and Sealed Secrets `v0.27.3` (official `controller.yaml`, which creates `sealed-secrets-controller` in `kube-system`, the default name `kubeseal` expects), creates the `default` AppProject, then applies the root app. After that Ansible does nothing.
4. **Expected:** `argocd-application-controller` (StatefulSet) and `argocd-repo-server` Ready; `sealed-secrets-controller 1/1`; AppProject `default` exists.

### 2.2 Secrets are safe in Git (`make seal`)
1. **Proves:** *"How do you prove secrets are safe in Git?"*
2. **Command:**
```bash
# (Re)seal: plaintext comes from env/prompt and is piped straight into kubeseal; nothing touches disk
ELASTIC_PASSWORD=... GRAFANA_ADMIN_PASSWORD=... KIBANA_ENCRYPTION_KEY=<existing key> GEMINI_API_KEY=... make seal   # = scripts/seal-secrets.sh local

ls gitops/secrets/local/
grep -c "kind: SealedSecret" gitops/secrets/local/*.yaml
grep -rniE "password: *[^ ]{1,}$|api_key: *[A-Za-z0-9]{10}" gitops/secrets/local/ | grep -v "Ag" || echo "no plaintext found"
git ls-files gitops/secrets/local
```
3. **Under the hood:** `scripts/seal-secrets.sh` runs `kubectl create secret generic ... --dry-run=client -o yaml | kubeseal --format yaml`, using the controller's public key (`kube-system/sealed-secrets-controller`). Output goes to `gitops/secrets/local/<name>.yaml`. Only the controller's private key (inside the cluster) can decrypt. Default `strict` scope binds each file to its exact name + namespace. Sealed: `elasticsearch-master-credentials`, `kibana-credentials`, `logstash-es-credentials` (ns `logging`); `grafana-admin-credentials`, `grafana-es-credentials` (ns `monitoring`); `triage-es-credentials`, `triage-llm-credentials` (ns `triage`). `GEMINI_API_KEY` unset → LLM secret is skipped. Resealing generates new ciphertext and **rotates `KIBANA_ENCRYPTION_KEY` unless you supply the old one**.
4. **Expected:** 7 files, each `kind: SealedSecret` with `encryptedData:` values starting with `Ag...` (long base64 blobs). The grep prints `no plaintext found`.

### 2.3 The controller decrypted them inside the cluster
1. **Proves:** *"Does the cluster really get the real values?"*
2. **Command:**
```bash
kubectl get sealedsecrets -A
kubectl -n logging get secret elasticsearch-master-credentials kibana-credentials logstash-es-credentials
kubectl -n monitoring get secret grafana-admin-credentials grafana-es-credentials
kubectl -n triage get secret triage-es-credentials triage-llm-credentials
kubectl -n kube-system logs deploy/sealed-secrets-controller --tail=10
```
3. **Under the hood:** Argo CD (app `platform-base`, wave 0) applies the SealedSecret CRs. The controller decrypts each into a regular `Secret` with the same name/namespace and an `ownerReference` back to the SealedSecret. The `triage` namespace is created in `platform-base` too so the secret has a home before wave 7.
4. **Expected:** every SealedSecret is listed, each Secret exists with `TYPE Opaque` and `DATA` > 0. Controller log shows `Updating logging/...` / `Event(... reason=Unsealed)`.

### 2.4 App-of-Apps and sync waves
1. **Proves:** *"How is ordering handled?"*
2. **Command:**
```bash
kubectl -n argocd get application root -o jsonpath='{.spec.source.path}{"\n"}'
make gitops-status
```
3. **Under the hood:** `root` renders the Helm chart in `gitops/apps`; each template is a child `Application` with a `sync-wave` annotation. Waves: **0** `platform-base` (namespaces, quotas, RBAC, SealedSecrets) → **1** `elasticsearch` → **2** `logstash` → **3** `filebeat`, `kibana` → **4** `kube-prometheus-stack` (also installs ServiceMonitor CRDs) → **5** `gcp-exporter` → **6** `smoke-test` (PostSync Job) → **7** `triage-agent`. Policy: `automated {prune, selfHeal}`, `CreateNamespace`, `ServerSideApply`, retry. `targetRevision` is `main`.
4. **Expected:** `gitops/apps` and a table with 10 rows (root + 9 children) in columns `NAME WAVE SYNC HEALTH`, with waves 0–7 shown (`root` has no wave).

### 2.5 `make gitops-wait`: whole platform converged
1. **Proves:** *"Is everything deployed and healthy?"*
2. **Command:**
```bash
make gitops-wait
```
3. **Under the hood:** polls `kubectl -n argocd get applications` every 15s until the count is ≥ `GITOPS_APPS` (10) and every app is `Synced` and `Healthy` (timeout `GITOPS_WAIT_TIMEOUT`=1800s).
4. **Expected:** `apps=10/10 not-ready=0` → `GitOps converged.` followed by 10 rows all `Synced   Healthy`.

### 2.6 LIVE self-heal demo
1. **Proves:** *"What stops someone changing the cluster by hand? Git is the source of truth."*
2. **Command** (two terminals):
```bash
# terminal 2: watch
kubectl -n logging get sts logstash -w
# terminal 1: sabotage
kubectl -n logging scale sts logstash --replicas=0
kubectl -n argocd get application logstash -o jsonpath='{.status.sync.status}{"\n"}'   # may briefly show OutOfSync
```
3. **Under the hood:** the `logstash` Application has `selfHeal: true`. Argo CD's controller detects the live state differs from the rendered Helm chart (`replicas: 1`, `gitops/values/logstash/values-local.yaml`) and re-applies it. No human action, no `kubectl` fix.
4. **Expected:** the watch shows `READY 0/0` and then returns to `1/1` within about a minute, and the Application ends `Synced / Healthy`. (If the workload name differs, check with `kubectl -n logging get sts,deploy`.)

---

## 3. Layers B & C: Logging pipeline

Pipeline: **nginx → container logs → Filebeat (DaemonSet) → Logstash :5044 (Grok) → Elasticsearch `logstash-k8s-YYYY.MM.dd` → Kibana**.

### 3.1 Deploy the workload
1. **Proves:** *"Show me something producing logs."*
2. **Command:**
```bash
make workload                      # nginx-demo (default)
# make workload WORKLOAD=vprofile  # 5-tier alternative
kubectl -n workload get pods
```
3. **Under the hood:** applies `workloads/test-app.yaml` (namespace `workload`, `nginx-config`, Deployment `nginx-demo` with an `nginx-exporter` sidecar). The pod carries `prometheus.io/scrape|port 9113|path` annotations, which the `kubernetes-pods-annotated` scrape job picks up, so monitoring needs no per-app config.
4. **Expected:** `deployment "nginx-demo" successfully rolled out`; pods `2/2 Running` (nginx + exporter).

### 3.2 `make smoke`: the 39 checks
1. **Proves:** *"How do you test the whole platform end to end?"*
2. **Command:**
```bash
make smoke       # = KUBECONFIG=... scripts/smoke-test.sh
```
3. **Under the hood** (`scripts/smoke-test.sh`, ~45s wait for propagation):
   1. **floci-gcp**: health endpoint responds; `docker.sock` is mounted.
   2. **Nodes**: API reachable, all nodes `Ready`.
   3. **Pods**: all pods in `logging`, `monitoring`, `workload` are Running and Ready.
   4. **Traffic**: port-forward to `nginx-demo`, expect `GET /` = 200 and `GET /this-page-does-not-exist` = 404, then 40 extra requests.
   5. **Elasticsearch** (basic auth, password read from `elasticsearch-master-credentials`): cluster health green/yellow; a `logstash-k8s-*` index exists; a doc with `http_status=404` + `client_ip` + `request_path` exists; fields `http_method request_path http_status bytes_sent log_level raw_message` are indexed; docs carry `kubernetes.namespace=workload`.
   6. **Prometheus**: UP targets > 0; scrape jobs matching `node-exporter`, `kube-state-metrics`, `gcp-stackdriver-exporter`; queries for Node Exporter, Kube State Metrics, GCP Exporter and the workload return series.
   7. **Layer E**: deployments `prometheus-mcp elasticsearch-mcp kubernetes-mcp triage-agent` ready; 3 RBAC assertions; `/healthz` ok; `/metrics` has `triage_runs_total`.
4. **Expected:** `PASS` lines throughout and a final box:
```
 Passed: 39   Failed: 0
Both pipelines are live end to end for nginx.
```
Exit code `0`.

### 3.3 Direct proof: parsed documents in Elasticsearch
1. **Proves:** *"Show me that raw logs became structured, enriched data."*
2. **Command:**
```bash
# terminal A
make elasticsearch
# terminal B  (ES_PW from section 0.2)
curl -s -u "elastic:$ES_PW" 'localhost:9200/_cat/indices/logstash-k8s-*?v'
curl -s -u "elastic:$ES_PW" 'localhost:9200/logstash-k8s-*/_search?size=1&pretty' \
  -H 'Content-Type: application/json' -d '{
  "query":{"bool":{"filter":[
    {"term":{"http_status":404}},
    {"term":{"kubernetes.namespace":"workload"}}]}},
  "sort":[{"@timestamp":"desc"}],
  "_source":["http_status","client_ip","request_path","http_method","bytes_sent","kubernetes.namespace","kubernetes.pod.name","@timestamp"]}'
```
3. **Under the hood:** Filebeat tails `/var/log/containers`, adds Kubernetes metadata (`kubernetes.*`) and ships to Logstash `:5044`. Logstash's grok in `gitops/values/logstash/values-local.yaml` matches the nginx combined format (`%{IPORHOST:client_ip} ... "%{WORD:http_method} %{DATA:request_path} HTTP/..." %{NUMBER:http_status:int} %{NUMBER:bytes_sent:int} ...`). A verbatim copy of the raw message is kept, and failures are tagged `_grok_nginx_access_failure`. Output index is `logstash-k8s-%{+YYYY.MM.dd}` with credentials from `logstash-es-credentials`.
4. **Expected:** `_cat/indices` lists `logstash-k8s-<today>` with `docs.count` > 0 and health `green`/`yellow`. The search returns a hit whose `_source` has `"http_status": 404`, a `client_ip`, `"request_path": "/this-page-does-not-exist"` (or `/missing-*`), `"http_method": "GET"`, and `kubernetes.namespace: "workload"`.

### 3.4 Generate traffic live, then find it
1. **Proves:** *"Do new events show up in real time?"*
2. **Command:**
```bash
kubectl -n workload port-forward svc/nginx-demo 8080:80 &
for i in $(seq 1 10); do curl -s -o /dev/null http://localhost:8080/demo-$i; done; kill %1
sleep 30
curl -s -u "elastic:$ES_PW" 'localhost:9200/logstash-k8s-*/_count?q=request_path:%22/demo-5%22'
```
3. **Under the hood:** same pipeline as 3.3; the ~30s covers Filebeat harvest + Logstash batch + ES refresh. (Check the nginx Service port with `kubectl -n workload get svc nginx-demo` if the forward fails.)
4. **Expected:** `{"count":1,...}` (or more).

### 3.5 Kibana
1. **Proves:** *"Where does an operator look at this?"*
2. **Command:** `make kibana`, open http://localhost:5601, log in as `elastic`. Create data view `logstash-k8s-*` → Discover → query `http_status:404`.
3. **Under the hood:** Kibana is a native manifest (`gitops/manifests/kibana/`) because the `elastic/kibana` 8.5.1 chart's pre-install hook breaks on internal `http://`. It logs in as `kibana_system` (an init container `set-kibana-system-password` aligns its password with the Secret). Readiness probes `/login`, since `/api/status` returns 401 with security on.
4. **Expected:** login works; Discover shows documents with fields `client_ip`, `http_status`, `request_path`, `kubernetes.*`.

---

## 4. Layer D: Metrics & Monitoring

### 4.1 All scrape targets UP
1. **Proves:** *"Is every exporter actually being scraped?"*
2. **Command:**
```bash
make prometheus       # separate terminal
curl -s localhost:9090/api/v1/targets \
 | jq -r '.data.activeTargets[] | "\(.labels.job)\t\(.health)"' | sort | uniq -c
curl -s --get localhost:9090/api/v1/query --data-urlencode 'query=up{job=~".*node-exporter.*|.*kube-state-metrics.*|.*gcp.*|.*stackdriver.*"}' \
 | jq -r '.data.result[] | "\(.metric.job) \(.value[1])"'
```
Or browse http://localhost:9090/targets.
3. **Under the hood:** kube-prometheus-stack (chart 65.5.1, wave 4) provides node-exporter, kube-state-metrics and the ServiceMonitor machinery. `gcp-stackdriver-exporter` is deployed by `gcp-exporter` (wave 5). The nginx exporter (port 9113) is found by the `kubernetes-pods-annotated` job from pod annotations.
4. **Expected:** `up` = `1` for node-exporter, kube-state-metrics, gcp-stackdriver-exporter; a `kubernetes-pods-annotated` target for `nginx-demo`; every target `up` (a few control-plane targets may be DOWN on k3s, which `make smoke` tolerates by requiring only UP > 0 and the named jobs).

### 4.2 Alert rules are loaded
1. **Proves:** *"What alerts exist and who fires them?"*
2. **Command:**
```bash
kubectl -n monitoring get prometheusrule
curl -s localhost:9090/api/v1/rules | jq -r '.data.groups[].rules[] | select(.type=="alerting") | .name' | grep -E 'Filebeat|Logstash|Elasticsearch|GCP|Workload'
```
3. **Under the hood:** `additionalPrometheusRulesMap.observability-platform` in `gitops/values/kube-prometheus-stack/values-*.yaml` defines `FilebeatDown`, `LogstashNotIngesting`, `ElasticsearchClusterUnhealthy`, `GCPExporterDown`, `WorkloadPodCrashLooping`. Idea: if the logging pipeline stops, nobody learns it *from* the logging pipeline, so metrics watch it. `WorkloadPodCrashLooping` (`increase(kube_pod_container_status_restarts_total{namespace!="kube-system"}[15m]) > 3`) is the alert the triage agent handles.
4. **Expected:** a PrometheusRule containing `observability-platform`; the 5 alert names listed.

### 4.3 Grafana
1. **Proves:** *"Show dashboards."*
2. **Command:** `make grafana` → http://localhost:3000 (credentials from section 0.2). Open Dashboards → Kubernetes / Node Exporter; Connections → Data sources.
3. **Under the hood:** Grafana ships with chart dashboards and datasources; its admin login comes from the SealedSecret `grafana-admin-credentials`, and `grafana-es-credentials` supplies the Elasticsearch datasource password.
4. **Expected:** Prometheus (and Elasticsearch) datasources show a green "working" test; node/pod dashboards show data.

### 4.4 In-cluster PostSync smoke-test Job
1. **Proves:** *"Does Argo CD verify itself after every sync?"*
2. **Command:**
```bash
kubectl -n argocd get application smoke-test
kubectl -n logging get job gitops-smoke-test
kubectl -n logging logs job/gitops-smoke-test
# re-run on demand
kubectl -n logging delete job gitops-smoke-test --ignore-not-found
kubectl apply -f gitops/hooks/smoke-test-job.yaml
kubectl -n logging logs -f job/gitops-smoke-test
```
3. **Under the hood:** `gitops/hooks/smoke-test-job.yaml` is an Argo CD **PostSync hook** (`hook-delete-policy: BeforeHookCreation`) run via the wave-6 `smoke-test` app, using `curlimages/curl:8.10.1`. It checks ES health is green/yellow (basic auth), Kibana is reachable on `:5601` (via `/login`), and Prometheus is ready with the node-exporter, kube-state-metrics and gcp-stackdriver-exporter targets.
4. **Expected:** `smoke-test` is `Synced / Healthy`; Job `COMPLETIONS 1/1`; the logs show each check passing and exit 0.

---

## 5. Layer E: AI Alert-Triage Agent & MCP Servers

Design to explain: **Alertmanager → `POST /alert` → triage-agent (FastAPI + OpenAI Agents SDK, Gemini via OpenAI-compatible API) → 3 MCP servers (Prometheus :8001, Elasticsearch :8002, Kubernetes :8003) → structured `TriageNote`**. The agent only reads and suggests commands; humans act.

### 5.1 Container CI-to-GitOps (GHCR immutable images + optional local fallback)
1. **Proves:** *"How are custom images built, scanned, and rolled out without manual `docker push` or `ctr` hacks?"*
2. **Command:**
```bash
grep -n "image:" gitops/manifests/triage/mcp-servers.yaml gitops/manifests/triage/triage-agent.yaml
kubectl -n triage get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
# Optional offline local fallback only:
# make triage-build
```
3. **Under the hood:** `.github/workflows/triage-images.yml` triggers on pushes to `agents/**` (or `workflow_dispatch`), builds `obs-mcp-servers` and `obs-triage-agent` (`linux/amd64`), scans both with **Trivy** (blocking on fixable `CRITICAL` CVEs), pushes immutable `:sha-<7chars>` and `:latest` tags to GHCR (`ghcr.io/zeyad200445/...`), and auto-commits the immutable tags back into `gitops/manifests/triage/` (`[skip ci]`). Argo CD pulls them automatically on both `k3s` and `GKE` (`imagePullPolicy: IfNotPresent`). `make triage-build` remains an optional local dev fallback.
4. **Expected:** manifests and running pods both show `ghcr.io/zeyad200445/obs-mcp-servers:sha-<7>` and `ghcr.io/zeyad200445/obs-triage-agent:sha-<7>`.

### 5.2 GitOps deployment
1. **Proves:** *"Is Layer E deployed by Git, not by hand?"*
2. **Command:**
```bash
make triage-deploy
kubectl -n argocd get application triage-agent
kubectl -n triage get pods
```
3. **Under the hood:** `triage-deploy` hard-refreshes the `root` and `triage-agent` Applications. `triage-agent` (wave 7) syncs `gitops/manifests/triage/` (`rbac-pvc.yaml`, `mcp-servers.yaml`, `triage-agent.yaml`, `runbooks-configmap.yaml`). It is enabled by `triageAgentEnabled: true` in `gitops/apps/values.yaml`. Secrets come from SealedSecrets `triage-es-credentials` and `triage-llm-credentials`.
4. **Expected:** `triage-agent   Synced   Healthy`; 4 pods `1/1 Running`: `prometheus-mcp`, `elasticsearch-mcp`, `kubernetes-mcp`, `triage-agent`.

### 5.3 `/healthz`: MCP servers reachable (and ES auth works)
1. **Proves:** *"Are all three tool servers connected to the agent?"*
2. **Command:**
```bash
kubectl -n triage port-forward svc/triage-agent 18080:8080 &
curl -s localhost:18080/healthz | jq
curl -s localhost:18080/metrics | grep triage_runs_total | head -3
```
3. **Under the hood:** `/healthz` issues an HTTP GET to each of `PROMETHEUS_MCP_URL`, `ELASTICSEARCH_MCP_URL`, `KUBERNETES_MCP_URL` (`http://<name>.triage.svc:800x/mcp`) with a 3s timeout; <500 = `ok`. Note this proves the MCP servers are *reachable*; `elasticsearch-mcp` authenticates to ES with Basic Auth (`ELASTICSEARCH_USERNAME`/`ELASTICSEARCH_PASSWORD` from `triage-es-credentials`), and its authenticated use is proven by a successful triage in 5.6.
4. **Expected:**
```json
{"status":"ok","queue_size":0,"mcp_servers":{"prometheus_mcp":"ok","elasticsearch_mcp":"ok","kubernetes_mcp":"ok"}}
```
and `triage_runs_total` lines (counter exposed on `/metrics`).

### 5.4 Read-only security invariant (live)
1. **Proves:** *"Prove the AI agent cannot mutate the cluster or steal secrets."*
2. **Command:**
```bash
for sa in kubernetes-mcp triage-agent prometheus-mcp elasticsearch-mcp; do
  echo "== $sa"
  for q in "get pods -n workload" "list pods -n workload" "get events -n workload" "get pods/log -n workload" \
           "get secrets -n workload" "list secrets -A" "get configmaps -n workload" \
           "delete pods -n workload" "patch deployments.apps -n workload" "delete deployments.apps -n workload" "create pods -n workload"; do
    printf '%-42s ' "$q"; kubectl auth can-i $q --as=system:serviceaccount:triage:$sa
  done
done
kubectl get clusterrole obs-triage-reader -o yaml | sed -n '/^rules/,$p'
kubectl -n triage get deploy -o custom-columns=NAME:.metadata.name,SA:.spec.template.spec.serviceAccountName,AUTOMOUNT:.spec.template.spec.automountServiceAccountToken
```
3. **Under the hood:** `gitops/manifests/triage/rbac-pvc.yaml` defines ClusterRole `obs-triage-reader` with only `get/list/watch` on `pods, pods/log, events, services, namespaces` and `deployments, replicasets, statefulsets, daemonsets`. **No secrets, no configmaps, no mutating verbs.** It is bound (`obs-triage-reader-binding`) **only** to ServiceAccount `kubernetes-mcp`. The other three ServiceAccounts have no bindings and `automountServiceAccountToken: false`, so those pods have no API token at all. `kubernetes_mcp.py` additionally restricts namespaces to `TRIAGE_ALLOWED_NAMESPACES=workload,monitoring,logging`. `make smoke` asserts the same three checks automatically.
4. **Expected:** for `kubernetes-mcp`: `yes` for get/list pods, get events, pods/log; **`no`** for secrets, configmaps, delete/patch/create. For `triage-agent`, `prometheus-mcp`, `elasticsearch-mcp`: **`no` for every line**. ClusterRole rules contain no `secrets`/`configmaps`. The last command shows `AUTOMOUNT false` for all deployments except `kubernetes-mcp` (`<none>` = default).

### 5.5 `make triage-eval`: 4/4 live fault injections
1. **Proves:** *"Does the agent really diagnose real failures, and how do you measure it?"*
2. **Command:**
```bash
python3 -m venv agents/.venv && . agents/.venv/bin/activate && pip install -r agents/triage-agent/requirements.txt httpx   # first time only
make triage-eval        # = KUBECONFIG=.floci/kubeconfig python3 agents/eval/run_eval.py
# terminal 2: kubectl -n workload get pods -w
```
3. **Under the hood:** `agents/eval/run_eval.py` port-forwards `svc/triage-agent` to `18080`, then for each case applies a fault manifest from `agents/eval/faults/` (`crashloop.yaml`, `image-pull.yaml`, `oom.yaml`, `bad-probe.yaml`), waits 20s, POSTs a synthetic Alertmanager payload (`WorkloadPodCrashLooping`, namespace `workload`) and polls `GET /triage/{fingerprint}` for up to 90s. A case passes when `outcome == "ok"` and ≥2 expected keywords appear in summary/likely_cause/evidence (e.g. `oom`, `137`, `32mi`; `readiness`, `9999`). Fault pods are deleted afterwards.
4. **Expected:**
```
==> Injecting fault: CrashLoopBackOff (DB connection refused)
    [PASS] confidence=... | duration=...s | matched=[...] | cause=...
... (ImagePullBackOff, OOMKilled, ReadinessProbe Failure x same format)
 Evaluation Hit Rate: 4 / 4
```
Exit code `0`. Needs `GEMINI_API_KEY` sealed and quota available.

### 5.6 Audit trail: `make triage-logs`
1. **Proves:** *"Can you audit what the AI did, and does it leak log contents?"*
2. **Command:**
```bash
make triage-logs        # = kubectl -n triage logs -l app=triage-agent --tail=50 -f
# non-following alternative:
kubectl -n triage logs -l app=triage-agent --tail=200 | grep -E 'tool_start|tool_end|triage_complete'
```
3. **Under the hood:** `AuditHooks` (in `agents/triage-agent/app/agent.py`) logs one JSON line per tool call: `tool_start` (tool name, `call_index`) and `tool_end` (`result_bytes` and a 16-char `result_sha256`), **never the result body**. So you can prove which tools ran and that results were unaltered without raw log text leaking into the agent's own logs. `triage_complete` records `outcome`, `confidence`, `duration_seconds`, `tool_calls`. Calls are capped by `TRIAGE_MAX_TOOL_CALLS=8`; repeat alerts are rate limited by `TRIAGE_COOLDOWN_MINUTES=10`.
4. **Expected:** lines like
```
{"event": "tool_start", "fingerprint": "eval-...", "tool": "get_workload_status", "call_index": 1}
{"event": "tool_end", "fingerprint": "eval-...", "tool": "get_workload_status", "result_bytes": 1832, "result_sha256": "3f9a..."}
{"event": "triage_complete", "fingerprint": "eval-...", "alertname": "WorkloadPodCrashLooping", "outcome": "ok", "confidence": "high", "duration_seconds": 14.2, "tool_calls": 3}
```
Point at: `tool_calls` ≤ 8, no log bodies, only hashes and byte counts.

### 5.7 Manual alert and stored report (`GET /triage/{fingerprint}`)
1. **Proves:** *"Show me what an operator actually receives."*
2. **Command:**
```bash
# port-forward from 5.3 must be running
curl -s -XPOST localhost:18080/alert -H 'content-type: application/json' -d '{
 "status":"firing","alerts":[{"status":"firing","fingerprint":"demo-1",
 "labels":{"alertname":"WorkloadPodCrashLooping","namespace":"workload","severity":"critical"},
 "annotations":{"summary":"Demo alert"}}]}'
sleep 30
curl -s localhost:18080/triage/demo-1 | jq
kubectl -n triage exec deploy/triage-agent -- ls /data/triage
# repeat POST within 10 min to show the cooldown
```
3. **Under the hood:** `/alert` queues `firing` alerts to a single sequential worker (resolved or cooling-down alerts are skipped). The worker runs the agent with runbooks from the `triage-runbooks` ConfigMap, calls MCP tools, and returns a pydantic `TriageNote` (`summary`, `evidence`, `likely_cause`, `confidence`, `suggested_commands`). It saves `<fingerprint>.json` and `.md` to the PVC `triage-reports-pvc` mounted at `/data/triage`, so reports survive restarts.
4. **Expected:** first call → `{"status":"accepted","queued":["demo-1"],"skipped":[]}`; repeat → `"skipped":["demo-1:cooldown"]`. `GET /triage/demo-1` → JSON with `"outcome":"ok"` and a `note` containing the 5 fields, with `suggested_commands` that are read-only/safe `kubectl` commands for a human to run. `ls` shows `demo-1.json demo-1.md`. An unknown fingerprint returns HTTP 404.
> Alertmanager wiring: `gitops/values/kube-prometheus-stack/values-*.yaml` routes `warning|critical` alerts to `http://triage-agent.triage.svc.cluster.local:8080/alert`. Alertmanager is **disabled** in `values-local.yaml`, so locally alerts are injected with the POST above; it is enabled in `values-gke.yaml`.

---

## 6. Teardown / Reset

| Goal | Command | Effect / safety |
|---|---|---|
| Nudge Argo CD to re-read Git | `make gitops-sync` | Hard-refreshes every Application. Safe. |
| Fix a drifted/degraded app | `kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite` | Safe; self-heal does the rest. |
| Remove workload only | `kubectl delete -f workloads/test-app.yaml` | Platform unaffected; redo with `make workload`. |
| Remove eval fault pods | `kubectl delete -f agents/eval/faults/ --ignore-not-found` | `run_eval.py` already cleans up. |
| Re-run bootstrap | `make deploy` | Idempotent Ansible; re-applies Argo CD/Sealed Secrets/root app. |
| Stop emulator, keep data | `make down` | Keeps `./.floci/data`. |
| Destroy local infra via Terraform | `make local-destroy` | Terraform destroy against the emulator. |
| **Full teardown** | `make clean` (= `local-destroy` + `nuke`) | **Destructive**: removes emulator state, `obs-*` containers, `.floci/`, kubeconfig. |
| Full bring-up from scratch | `make all` | Requires SealedSecrets committed *for the new cluster's key*. |

> [!WARNING]
> After a full teardown, the new cluster has a **new Sealed Secrets key pair**, so the old `gitops/secrets/local/*.yaml` cannot be decrypted. Run `make deploy`, then `make seal` (supplying the previous `KIBANA_ENCRYPTION_KEY` if you want to keep it), commit and push `gitops/secrets/`, and then `make gitops-wait`. Layer E images are pulled automatically from GHCR (only re-run `make triage-build` if using the optional local image fallback).

---

## 7. One-Minute Architecture Answer

*Terraform provisions the (emulated) GCP project and a GKE cluster, locally a real k3s container created by floci-gcp. One Ansible playbook bootstraps Argo CD Core, the Sealed Secrets controller and a single root Application. From then on Git is the source of truth: Argo CD deploys 9 child apps in ordered sync waves (0–7): platform base and sealed secrets, Elasticsearch, Logstash, Filebeat and Kibana, kube-prometheus-stack, the GCP exporter, a PostSync smoke test, and a read-only AI triage agent with 3 MCP servers. Secrets are encrypted before they ever reach Git. Self-heal reverts manual drift. `make smoke` proves 39 end-to-end checks, and `make triage-eval` measures the AI agent against 4 injected faults.*

| Likely question | Jump to |
|---|---|
| Are secrets safe? | 2.2, 2.3 |
| What if someone edits the cluster? | 2.6 |
| Does logging really work? | 3.2, 3.3 |
| Is monitoring complete? | 4.1, 4.2 |
| Can the AI break things? | 5.4 |
| How do you know the AI is right? | 5.5, 5.7 |
| What did the AI do? | 5.6 |
