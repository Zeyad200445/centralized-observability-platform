# GitOps (Argo CD, App-of-Apps)

```
root-app.yaml  ->  apps/ (Helm chart; templates = 9 child Applications, 10 apps total)
```

| Wave | Application | Source | Notes |
|---|---|---|---|
| n/a | `root` | `root-app.yaml` -> `apps/` | Renders the 9 child Applications below |
| 0 | `platform-base` | `manifests/platform-base/<env>` + `secrets/<env>` | Namespaces (`workload`, `logging`, `monitoring`, `triage`), quotas, RBAC, and all 7 SealedSecrets |
| 1 | `elasticsearch` | `elastic/elasticsearch` (8.5.1) + `values/elasticsearch` | Elasticsearch StatefulSet (`http://` local, `https://` GKE) |
| 2 | `logstash` | `elastic/logstash` (8.5.1) + `values/logstash` | Beats `:5044` -> Grok filter -> `logstash-k8s-YYYY.MM.dd` |
| 3 | `filebeat` | `elastic/filebeat` (8.5.1) + `values/filebeat` | DaemonSet shipping `/var/log/containers` to Logstash |
| 3 | `kibana` | `manifests/kibana/` (native K8s manifests) | Runs as `kibana_system` (`set-kibana-system-password` initContainer); readiness probe on `/login` |
| 4 | `kube-prometheus-stack` | chart `65.5.1` + `values/kube-prometheus-stack` | Prometheus, Grafana, exporters, alert rules, Alertmanager webhook (`values-gke.yaml` enabled; `values-local.yaml` disabled) |
| 5 | `gcp-exporter` | `manifests/gcp-exporter/<env>` | GCP Stackdriver exporter + egress NetworkPolicy |
| 6 | `smoke-test` | `hooks/` | PostSync Job (`gitops-smoke-test`): ES health (Basic Auth), Kibana `/login`, Prometheus targets |
| 7 | `triage-agent` | `manifests/triage/` | Layer E: 3 read-only MCP servers + `triage-agent` (`:8080`); immutable GHCR `:sha-<7>` tags auto-bumped by `.github/workflows/triage-images.yml` |

- **Environment:** `env` parameter in `root-app.yaml` (`local` | `gke`) selects `values-<env>.yaml` and `<env>` manifest directories (`targetRevision: main`).
- **Sync Policy:** All child apps use `syncPolicy.automated` (`prune: true`, `selfHeal: true`), `CreateNamespace=true`, `ServerSideApply=true`, and retry.
- **Secrets:** Run `scripts/seal-secrets.sh <env>` (or `make seal GITOPS_ENV=<env>`) from the repo root and commit `gitops/secrets/<env>/`. This produces 7 SealedSecrets (`elasticsearch-master-credentials`, `kibana-credentials`, `logstash-es-credentials` in `logging`; `grafana-admin-credentials`, `grafana-es-credentials` in `monitoring`; `triage-es-credentials`, `triage-llm-credentials` in `triage`).
- **Requirement:** Argo CD >= 2.6 (multi-source support). Installed locally via `make deploy` as Argo CD Core (`v2.13.3`, no UI).

## PostSync Smoke Test Hook

`gitops/hooks/smoke-test-job.yaml` is an Argo CD `PostSync` hook `Job` (`argocd.argoproj.io/hook: PostSync`) that validates Elasticsearch cluster health (with Basic Auth from `elasticsearch-master-credentials`), Kibana `/login`, and Prometheus readiness/targets from inside the cluster.

- **Wired into Argo CD:** The wave-6 `smoke-test` Application (`apps/templates/smoke-test.yaml`) points at `gitops/hooks`, so the Job runs automatically after each sync of that app.
- **Run manually:**
  ```bash
  kubectl delete job gitops-smoke-test -n logging --ignore-not-found
  kubectl apply -f gitops/hooks/smoke-test-job.yaml
  kubectl -n logging logs -f job/gitops-smoke-test
  ```
- **Full E2E test (39 checks, including traffic generation, Logstash Grok checks, and Layer E RBAC/healthz):** run `make smoke` (`./scripts/smoke-test.sh`).
