# Demo links

**The per-cluster link sheet is NOT in git.** It is generated into
`../.state/<guid>/DEMO-LINKS.md`, which is gitignored, alongside the other
per-cluster artefacts (`seats.htpasswd`, `broker.env`).

This file used to be a committed snapshot of one cluster. That is how it came
to describe `s4p7f` — 30 seats, `qwen3-235b-a22b`, the operator path — long
after that cluster was gone, while being the first thing anyone opened. A
cluster-specific document in git is stale by construction and cannot be right
for the next order.

## Generate it

```bash
./demo-urls.sh            # stage-ready URLs, QR code, model provider
./demo-urls.sh 3          # use agentic-user3 for the FantaCo UI links
```

`demo-urls.sh` reads the cluster, not a file: the audience code comes off a
seat Route hostname (`claw-<code>-user<N>`, which is what the broker derives
its id from) and the status key from `secret/session-broker-status`. It works
on a GitOps install, where `.state/<guid>/broker.env` never exists because the
`broker-refresh` hook registers the pool from inside the cluster.

Everything else is `oc get route -A`.

## Which topology am I on?

This decides whether half the older runbooks apply at all.

```bash
oc get crd | grep -c claws   # 0 = SANDBOXED (OpenShell), 1 = operator path
```

**Sandboxed** seats have no Claw CR, no `deployment/instance`, no `app=claw`
pods and no `audience` Route. The attendee entry point is the
`openshell-console` Route (`claw-<code>-user<N>`), and the agent runs in an
`agentic-user<N>--claw` pod in the `openshell` namespace. Anything starting
`oc get claw` or `oc exec deployment/instance` is operator-path only —
`demo-preflight.sh` and `demo-flow-test.sh` both are, and the former now
refuses to run rather than reporting nonsense.

## Verifying a cluster

```bash
SEATS=<n> ./install-gitops.sh --verify
```

Checks Applications, sandboxes Ready, console proxies, per-seat MaaS keys, a
real inference through the gateway, the log collector, the Limitador scrape
label, the broker pool and RHCL stability. **Argo reading green is not
evidence** — on rosa-jm92h, 618 Applications were green while the broker pool
held 0 seats and every attendee URL was dead.

## Things that are true on every cluster

- **Seat login** is `agentic-user<N>` via the **`seats`** identity provider,
  not the admin one. The password is derived, never stored:
  `printf '%s-seats-v1' "$GUID" | shasum -a 256 | cut -c1-12`. The chart
  derives it identically, which is how `seat-keys` logs in as each seat.
- **Broker `/admin/*` is 403 from outside**, by design. `/status?key=…` is an
  HTML dashboard and `/status/api?key=…` is the JSON. To clear assignments
  between rehearsals without changing the audience code (so the QR survives):
  ```bash
  POD=$(oc get pods -n session-broker --no-headers \
         | awk '/^session-broker-[a-z0-9]+-/ && $3=="Running"{print $1; exit}')
  oc exec -n session-broker "$POD" -- \
    sh -c 'curl -s -X POST "http://localhost:3000/admin/reset?key=$BROKER_STATUS_KEY"'
  ```
- **A plain GET on an MCP route returns 406.** That means UP.
- **`max_tokens` must be generous on a reasoning model.** `amazon-ergo-a55b`
  bills its thinking to `completion_tokens` before any content exists, so a
  small budget returns HTTP 200, `finish_reason: "length"` and an **empty
  string**. 5 and 20 give nothing; 512 answers. Smoke tests that only read the
  status code pass while printing nothing.
- **`.env` can carry a stale `LLM_MODEL_NAME`.** `MAAS_MODEL` is the value
  handed to the chart and the one the RHDP key actually serves; prefer it.
- **MLflow's first sync fails** with `ComparisonError: DeadlineExceeded` and
  sits Unknown/Healthy — it clones a 1.5 GB monorepo to render an 80 KB chart.
  The repo-server cache warms and it resolves itself. Do not "fix" it.
- **`broker` goes Degraded mid-install** while Tekton builds its image, then
  recovers on image-pull backoff.
