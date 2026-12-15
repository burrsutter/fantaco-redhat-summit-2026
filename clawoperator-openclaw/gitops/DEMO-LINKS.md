# Demo links — `rosa-jm92h`

ROSA **HCP** cluster `rosa-jm92h.8yvu.p3.openshiftapps.com`, us-east-2,
installed with `../install-gitops.sh` from branch `feat/gitops-openclaw-demo`.
**150 sandboxed seats**, model `amazon-ergo-a55b`, 14 nodes
(2 x m6a.xlarge + 12 x m6a.4xlarge).

Regenerate for another cluster with `../demo-urls.sh`, or read the routes
directly — every link below is `oc get route -A`, not written by hand.

> **This is a SANDBOXED (OpenShell) install, not the operator path.** There is
> no Claw CR, no `claws` CRD, no `deployment/instance`, no `audience` Route.
> Anything in the older runbooks that starts `oc get claw` does not apply.
> `../demo-preflight.sh` refuses to run here by design and tells you so.

## For attendees

One URL for everyone. The broker assigns a free seat per visitor:

```
https://session-broker-session-broker.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com/4fb90
```

`../demo-urls.sh` prints this with a scannable QR code.

Individual seats, if you need to hand one out directly:

```
https://claw-4fb90-user<N>.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com   N = 1..150
```

The `4fb90` code is derived from the cluster GUID and is stable for the life
of the cluster. **Prefer a `claw-…-user<N>` URL when testing before the
event** — hitting the audience URL consumes a seat assignment.

**Login:** `agentic-user<N>`, via the **`seats`** identity provider on the
login page. Not `cluster-admin`, which is the admin htpasswd IdP.

One shared password for every seat, derived rather than random — never
committed, compute it when you need it:

```bash
printf '%s-seats-v1' "$GUID" | shasum -a 256 | cut -c1-12
```

The chart derives it the same way, which is why `seat-keys` can log in as each
seat to mint its key. Any attendee can log in as any other seat — right for a
workshop where it goes on a slide, wrong to leave running afterwards.

## Presenter and platform

| What | URL |
|---|---|
| OpenShift console | <https://console-openshift-console.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| RHOAI dashboard | <https://rhods-dashboard-redhat-ods-applications.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| MaaS gateway | <https://maas.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| ArgoCD | <https://openshift-gitops-server-openshift-gitops.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| OpenShell console | <https://openshell-console.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| Model catalog | <https://model-catalog.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| Data science gateway | <https://data-science-gateway.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| RH AI | <https://rh-ai.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |

Console admin: `cluster-admin`, password from the RHDP order page.

**There is no Keycloak/`sso` route on this cluster** — that is an RHDP
sandbox thing and ROSA does not have it. Older link lists include it.

### Broker status board

```bash
# the key is on the cluster, not in .state/ on a GitOps install
oc get secret session-broker-status -n session-broker \
  -o jsonpath='{.data.status-key}' | base64 -d
```

Then `https://session-broker-session-broker.apps.…/status?key=<key>`.
`/status` is an HTML dashboard; `/status/api?key=…` returns the JSON.

`/admin/*` is **403 from outside** and that is deliberate. To clear
assignments between rehearsals without changing the audience code:

```bash
POD=$(oc get pods -n session-broker --no-headers \
       | awk '/^session-broker-[a-z0-9]+-/ && $3=="Running"{print $1; exit}')
oc exec -n session-broker "$POD" -- \
  sh -c 'curl -s -X POST "http://localhost:3000/admin/reset?key=$BROKER_STATUS_KEY"'
```

The audience code and therefore the QR code survive a reset; only
assignments are wiped.

### Observability

| What | URL |
|---|---|
| Logs (console) | <https://console-openshift-console.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com/monitoring/logs> |
| Loki | <https://logging-loki-openshift-logging.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| Cluster Thanos | <https://thanos-querier-openshift-monitoring.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| RHOAI Prometheus | <https://data-science-prometheus-route-redhat-ods-monitoring.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| RHOAI Thanos | <https://data-science-thanos-querier-route-redhat-ods-monitoring.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| NooBaa (object store) | <https://noobaa-mgmt-openshift-storage.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |
| Tekton results API | <https://tekton-results-api-openshift-pipelines.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com> |

**Standalone MLflow has no route** — reach it in-cluster at
`http://mlflow.mlflow.svc.cluster.local:5000`, or port-forward. Grafana and
Langfuse are not deployed here, so `demo-urls.sh` reporting "route not found"
for those three is correct, not a fault.

## Per-seat backends

Each `agentic-user<N>` namespace exposes, mostly for debugging:

```
fantaco-customer-service-agentic-user<N>...    REST backends (UI at /customers/index.html)
fantaco-product-service-agentic-user<N>...     (/catalog/index.html)
fantaco-sales-order-service-agentic-user<N>... (/orders/index.html)
mcp-customer-route-agentic-user<N>...          MCP servers — a plain GET on /mcp
mcp-product-route-agentic-user<N>...           returns 406, and 406 means UP
mcp-sales-order-route-agentic-user<N>...
openshell-console                              the seat itself (claw-4fb90-user<N>)
```

## Checking it is actually working

The one command that matters — it proves function, not just Argo green:

```bash
SEATS=150 ../install-gitops.sh --verify
```

It checks Applications, sandboxes Ready, console proxies, per-seat MaaS keys,
a real inference through the gateway, the log collector, the Limitador scrape
label, the broker pool and RHCL stability. **Argo reading green is not
evidence** — on this cluster 618 Applications were green while the broker pool
held 0 seats and every attendee URL was dead.

Spot-check a seat by hand:

```bash
K=$(oc get secret maas-api-key -n agentic-user1 -o jsonpath='{.data.api-key}' | base64 -d)
curl -s https://maas.apps.rosa.rosa-jm92h.8yvu.p3.openshiftapps.com/v1/chat/completions \
  -H "Authorization: Bearer $K" -H 'Content-Type: application/json' \
  -d '{"model":"amazon-ergo-a55b","messages":[{"role":"user","content":"say ready"}],"max_tokens":512}'
```

**`max_tokens` must be generous.** `amazon-ergo-a55b` is a reasoning model and
bills its thinking to `completion_tokens` before any content exists, so a small
budget returns HTTP 200, `finish_reason: "length"` and an **empty string**. 5
and 20 give nothing; 512 answers.

## Known quirks on this cluster

- **MaaS key budget is $100**, no expiry, no rate limit, scoped to
  `amazon-ergo-a55b` only. Check spend against
  `https://maas-rhdp.apps.maas.redhatworkshops.io/key/info` with the upstream
  key from `.env` as a bearer token.
- **`.env` still carries `LLM_MODEL_NAME=qwen3-235b-a22b`**, which is stale and
  not what the chart uses. `MAAS_MODEL` is the real one.
- **First sync of the MLflow Application fails** with
  `ComparisonError: DeadlineExceeded` and sits Unknown/Healthy. It sources a
  1.5 GB monorepo to render an 80 KB chart; the repo-server cache warms and it
  resolves itself. Do not "fix" it.
- **`broker` goes Degraded mid-install** while the Tekton build produces its
  image. Recovers on image-pull backoff.
