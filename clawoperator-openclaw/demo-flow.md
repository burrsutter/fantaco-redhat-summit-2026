# Demo flow — OpenClaw on OpenShift, sandboxed (OpenShell)

The presenter script for the **sandboxed** demo: every attendee's agent runs
inside an OpenShell sandbox, under a policy the supervisor enforces at layer 7.

> There was no document for this. The narrative existed only inside
> `demo-flow-test.sh`, which drives `deployment/instance` — the claw-operator
> path — and has therefore been unrunnable since the sandboxed cutover. Every
> prompt and every output below was replayed against **cluster-rzb4m**,
> 30 tenants, 15 Dec 2026.

Related: [`demo-flow-test-sandboxed.sh`](demo-flow-test-sandboxed.sh) replays
the three load-bearing beats against every tenant and reports pass/fail.

---

## 0. Pre-flight — ten minutes before

```bash
./install-gitops.sh --verify        # or, per tenant:
./demo-flow-test-sandboxed.sh       # reply / tools / policy, every tenant
```

What the room needs, and nothing else:

| | |
|---|---|
| attendee URL | the broker's `/<audience-code>` — hands each visitor one seat |
| presenter | the OpenShell console: every workspace, sandbox and policy on one page |

**Check the broker pool is not already assigned.** Every cookie-less GET takes
a seat, and link-unfurling bots count. `assigned` should be 0:

```bash
curl -s "https://<broker>/status/api?key=<status-key>" | python3 -m json.tool
```

---

## 1. Introduction

> *"Your name is FantaBot"* → *"My name is Sally Sellers"*

Plain conversation. The point is only that it is **their** agent, with memory,
not a shared chatbot.

## 2. Teach it a skill

> *"Create a skill that greets me as a friend"*

The agent writes the skill into its own workspace. Worth saying out loud that
the workspace is a PVC with `shutdownPolicy: Retain`, so the skill survives a
pod restart — this is not a scratch container.

## 3. Customer details — the tools wake up

> **"show me the details of Tech Solutions"**

Verified on rzb4m — **five** MCP calls across two servers, zero failures:

```
customer__search_customers        customer__get_customer_detail
customer__get_customer_projects   customer__get_project_detail
sales-order__search_sales_orders
```

This is the beat that proves the agent is wired to real systems. Each attendee
has their **own** FantaCo backends and Postgres, so their writes are theirs.

## 4–5. A personal skill, then use it

> *"Remember that Tech Solutions prefers email over calls"* → ask again later

Same point as 2, but now the skill carries business context the agent applies
without being told.

## 6. Quote builder — the agent writes

> **"/quote-builder Start a new project NovaSpark Enchanted Forest"**
> then *"give me a draft email for that quote so I can send to Priya"*

Verified: `customer__search_customers`, **`customer__create_project`**,
`product__search_products`. Note the middle one — this is a **write**, not a
lookup. The agent is changing the business system.

## 7. Network isolation — the beat everything else is setting up

> **"give me the NASA APOD"**

The agent cannot reach it, and the refusal is the product. Verified on rzb4m —
the agent answers (`stopReason: stop`) having called **no tools**, because the
socket never opened:

```
NET:REFUSE [MED] DENIED apod.nasa.gov [reason:policy_dns_ineligible]
CONFIG:OBSERVATION Policy DNS staged unapproved name apod.nasa.gov
                   synthetic=198.18.0.11 for TCP policy review
```

That is **deny-by-default**: `apod.nasa.gov` is in no policy, so Policy DNS
hands back a synthetic address and the connection is refused before it is
made. Note the second line — the attempt is *staged for review*, so the
refusal is auditable rather than silent.

Now contrast it with a host that IS allowed, where the refusal lands a layer
higher:

```
HTTP:GET  [INFO] ALLOWED GET  https://github.com/       [policy:github_readonly engine:l7]
HTTP:POST [MED]  DENIED  POST https://github.com/x/y    [policy:github_readonly engine:l7]
          reason=POST /x/y not permitted by policy
CONFIG:PUBLISHED  Policy DNS mapped github.com resolved=4.234.47.112 synthetic=198.18.0.9
```

**Read that carefully before presenting it.** `GET github → 200` is *correct*
on the default `policy-open.yaml` ("GitLab full + GitHub read-only"). The
contrast is not the host, it is the **method**: the host is allowed, the write
is refused, at layer 7, naming the policy and the rule. A host-level allowlist
cannot express that, and a firewall cannot see it.

Two tenants side by side make the stronger version of the point, because the
two refusals are **not the same refusal**:

- `policy-open` allows the host but not the method → L7 denial, named policy
- `policy-secured` omits the host entirely → deny-by-default, the socket never opens

Show the OpenShell console here: the policy each sandbox is running, live.

---

## Troubleshooting

**`oc exec` into the sandbox gives "network connection error".**
Expected, and not a fault. The supervisor mediates egress for its own process
tree; a process spawned by `oc exec` is a sibling of that tree and has no
network at all. The agent reports
`FailoverError: LLM request failed: network connection error` and the
supervisor log shows *nothing*, because the request never reached it. This
cost an hour on rzb4m. Use `openshell sandbox exec`, which runs inside the
boundary — that is what the test script does.

**The agent answers but the dashboard shows no metrics.**
Instruments register lazily. A sandbox that has not served a turn since its
last restart exports exactly one family, `openclaw_telemetry_exporter_total`,
which looks identical to a broken plugin. One turn takes it to 13.

**The MCP catalog page is empty.**
Different thing from the agent's tools — the catalog is a ConfigMap read by
the dashboard, and the agent does not use it. The agent can be calling all
three servers while the page is blank.

**A seat shows the full-house page.** Check `assigned` in the broker status;
something consumed the pool. Link-unfurl bots do this.
