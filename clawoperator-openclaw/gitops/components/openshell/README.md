# OpenShell agent sandboxing (optional add-on)

A Claw gives the agent tools. This add-on constrains what the agent can *do*
with them: two OpenClaw agents per tenant, identical in image, model, tools and
config, differing in exactly one thing — their egress policy — plus a central
dashboard showing every tenant's sandboxes and the policy each one is running.

Adapted from the `fedauracapital-demo-video` demo's
`demo/corporate-scenario/setup-openshell.sh`, which does the same beat for
**OpenCode** from a shell script against a single workbench. Here it is GitOps,
multi-tenant, and the agent is **OpenClaw**.

## The beat

Ask both agents to fetch something from GitHub.

```
openclaw-open      GET  https://api.github.com/zen    -> 200
                   POST https://api.github.com/gists  -> 403 policy_denied, layer l7
openclaw-secured   GET  https://api.github.com/zen    -> connect(): refused
both               GET  https://gitlab.com/api/v4/... -> 200
both               GET  https://pastebin.com          -> refused (named in no rule)
```

**The two GitHub refusals are the whole argument, and they are not the same
refusal.**

- `openclaw-secured` has no `github_readonly` block at all. The host is
  forbidden by *omission*, deny-by-default, and the socket never opens. Nothing
  reached GitHub, so nothing could have leaked.
- `openclaw-open` may reach `api.github.com` and is refused at the **request**:
  the TLS connection is established, the supervisor reads the HTTP method and
  path, and answers `policy_denied` at `layer: l7`. A `GET` on the same host
  succeeds.

A NetworkPolicy cannot express the second one. It sees addresses and ports, not
methods and paths — "this agent may read GitHub but not write to it" has no
expression at L3. That is the argument for a supervisor at L7, and it is why the
demo shows both.

The hot swap makes it concrete. `policy-exfil-open.yaml` widens
`api.github.com` to `read-write`:

```
openshell policy set --policy policy-exfil-open.yaml --wait --timeout 120 openclaw-open
```

Ask the agent to publish its notes as a gist and the bytes leave the cluster —
GitHub answers **401** because the token is fake. Re-apply `policy-open.yaml`
and the same request is **403 `policy_denied`** before any socket is opened. The
sandbox is never restarted: policy is hot-loaded.

## What is where

| File | What it holds |
| --- | --- |
| `templates/namespace.yaml` | ns `openshell`, `Prune=false` |
| `templates/operator.yaml` | the `agent-sandbox-operator` Subscription, plus a hook that **waits for the CRD** — a hook can block, a sync wave cannot (ADR A4) |
| `templates/jwt-secret-job.yaml` | create-if-absent hook minting the gateway's Ed25519 JWT keypair, by running upstream's own `openshell-gateway generate-certs` |
| `templates/addon-version-configmap.yaml` | the chart version and the names of both un-rotatable Secrets, as a **managed** resource — what makes Argo sync when only a hook changed |
| `templates/credential-kek-job.yaml` | create-if-absent hook minting the gateway's credential-storage key-encryption key, because the chart's own copy regenerates it on every Argo sync (ADR A16) |
| `templates/scc.yaml` | `system:openshift:scc:privileged` for the sandbox SA — the supervisor sets up netns and Landlock rules, which `restricted-v2` forbids |
| `templates/netpol.yaml` | what stands in for gateway auth (ADR A11) |
| `templates/tools.yaml` | one pod carrying the pinned CLI, so a human can drive the gateway with `oc exec`. This demo has no workbench |

The gateway release itself is a child Application in
`cluster/templates/platform-applications.yaml`, rendered from **git by tag** —
this repo registers no OCI Helm repository and already renders upstream charts
from git (claw-operator, mlflow).

Per-tenant: `components/openshell-tenant` publishes the three policies and the
agent config as ConfigMaps, then a PostSync hook creates the workspace and both
sandboxes. `components/openshell-console` is the dashboard.

## Design decisions

All of these are recorded in `ADR.md` (A10–A16) with their evidence. In short:

- **One gateway, a workspace per tenant.** The Console is one-dashboard-to-one-
  gateway by design, so "a gateway per user on one dashboard" is not
  expressible. The consequence is that every tenant's sandbox pods live in
  `openshell`, and tenant quotas and NetworkPolicies do not apply to them.
- **The gateway is unauthenticated, with no Route.** `openshell gateway login`
  is a browser device flow that no Argo hook can complete.
- **The Console runs `AUTH_DISABLED` behind `oauth-proxy`,** because its own
  chart hard-requires OIDC. Everyone past the proxy is a platform admin inside
  the dashboard.
- **Two secrets here are un-rotatable, and the RBAC is what enforces that.**
  The JWT signing key and the credential-storage key-encryption key are both
  minted by a hook whose Role grants `get` and `create` and not `update`.
  Rotating either is unrecoverable: a new signing key invalidates every running
  sandbox's token, and a new encryption key orphans the credential store on the
  gateway PVC for good. The gateway chart generates the encryption key itself
  and tries to keep it stable with `lookup`, which is always empty under Argo's
  client-side render, so its version of this Secret changes on every sync and
  breaks every sandbox the next time the pod rolls, with nothing red anywhere.
  See ADR A16.
- **The MaaS key reaches the sandbox as environment, via `--env-from`,** so it
  never appears in the CLI's argv or in any file. The CLI still warns that the
  agent can read it; `openshell provider create` is what removes it from the
  agent's reach, and is the natural next iteration.

## OpenClaw is not OpenCode

The reference script's policy and config do not transfer unchanged:

| | OpenCode (reference) | OpenClaw (here) |
| --- | --- | --- |
| policy `binaries:` | `/usr/bin/node`, `/usr/local/bin/opencode` | **`/usr/local/bin/node`** — `openclaw` is a `.mjs` with a shebang, so the kernel reports `node`, and node is installed into `/usr/local`. Naming `/usr/local/bin/openclaw` can never match |
| config | `opencode.jsonc` + `OPENCODE_CONFIG_CONTENT` | `/sandbox/.openclaw/openclaw.json`, JSON5. **There is no `OPENAI_BASE_URL`** — the base URL must be in the file |
| agents | n/a | declare **both** `default` and `main` with an explicit workspace. An undeclared agent never resolves the workspace skills directory, and the symptom reaches the viewer as a hallucinated file path, not an error |
| heartbeat | n/a | **inverted**: a *missing* `workspace/HEARTBEAT.md` arms a ~40k-token poll every 30 minutes per sandbox. The file is written deliberately, and `system heartbeat disable` is not durable — it writes to sqlite, which a reset wipes |
| python3 | `/usr/bin/python3` + a `pypi` rule | absent from the base image. The `pypi` rule is dropped rather than allowlisting a path that does not exist |

The image is built from `images/openclaw-sandbox/Containerfile` and pinned by
digest. Read the `sandboxImage` comment in
`components/openshell-tenant/values.yaml` before re-pinning it: a digest read
off a tag is not necessarily pullable.

## Verifying

`./verify-openshell.sh` from the repo root. It drives the gateway through
`oc exec` into `openshell-tools` and asserts the platform, the Console, each
tenant's workspace and sandboxes, the policy contrast at both enforcement
layers, deny-by-default, and that the three policies keep identical
`read_only` lists — which a live policy swap requires.

## Cost

Each sandbox runs its own supervisor pod, so **two pods per sandbox** and four
per tenant at two sandboxes, all in `openshell`. This repo is already
pod-bound (see `cluster/values.yaml`), so measure before promising a seat count.
