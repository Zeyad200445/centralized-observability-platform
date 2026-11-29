# GitOps (Argo CD, App-of-Apps)

```
root-app.yaml  ->  apps/ (Helm chart; templates = child Applications)
```

| Wave | Application | Source |
|---|---|---|
| 0 | platform-base | manifests/platform-base/<env> (namespaces, RBAC) + secrets/<env> (SealedSecrets) |
| 1 | elasticsearch | elastic/elasticsearch + values/elasticsearch |
| 2 | logstash | elastic/logstash |
| 3 | filebeat, kibana | elastic/filebeat, elastic/kibana |
| 4 | kube-prometheus-stack | includes alert rules (additionalPrometheusRulesMap) |
| 5 | gcp-exporter | manifests/gcp-exporter/<env> |
| 6 | smoke-test | hooks/ (PostSync Job: Elasticsearch, Kibana, Prometheus checks) |

Environment: `env` parameter in root-app.yaml (`local` | `gke`) selects `values-<env>.yaml`.
Secrets: run `scripts/seal-secrets.sh <env>` (repo root) and commit gitops/secrets/<env>/.
Requires Argo CD >= 2.6 (multi-source) with Application health checks.

## PostSync Smoke Test Hook

`gitops/hooks/smoke-test-job.yaml` is an Argo CD `PostSync` hook `Job` (`argocd.argoproj.io/hook: PostSync`) that validates Elasticsearch health, Kibana `/api/status`, and Prometheus readiness/targets from inside the cluster.

- **Wired into Argo CD:** the wave-6 `smoke-test` Application (`apps/templates/smoke-test.yaml`) points at `gitops/hooks`, so the Job runs automatically after each sync of that app.
- **Run manually:**
  ```bash
  kubectl delete job gitops-smoke-test -n logging --ignore-not-found
  kubectl apply -f gitops/hooks/smoke-test-job.yaml
  kubectl -n logging logs -f job/gitops-smoke-test
  ```
- **Full E2E test (including traffic generation + Logstash Grok checks):** run `./scripts/smoke-test.sh`.

