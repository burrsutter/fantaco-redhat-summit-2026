{{/*
THE TENANT NAMESPACE, DEMANDED RATHER THAN ASSUMED.

Rendering without it did not fail. It rendered exit 0 and produced
`mcp-customer-service..svc.cluster.local` -- a double dot, invalid DNS -- in
BOTH the policy allowlist and the agent config, an empty metadata.namespace,
and an empty workspace name. Every object applies, the Application goes green,
and the agent has no MCP server it can reach. That is the exact shape of
failure this repo keeps re-diagnosing (AGENTS.md: "a green Argo Application is
not evidence that anything happened"), so the value is demanded once, here,
and every template in this chart reads the namespace through this helper.

The tenant chart always forwards it, so this guard is for the component
rendered on its own -- which is how anyone debugging it will render it.
*/}}
{{- define "openshellTenant.ns" -}}
{{- required "set tenant.namespace (the tenant's namespace, e.g. user-abc12-claws)" .Values.tenant.namespace -}}
{{- end -}}

{{/*
THE WORKSPACE NAME IS CAPPED AT 19 CHARACTERS BY THE GATEWAY, and that cap is
lower than anything else in this repo -- a Kubernetes namespace allows 63.

Upstream states it on the flag itself (crates/openshell-cli/src/main.rs at
v0.1.9, `workspace create --name`): "DNS-1123 label: lowercase alphanumeric and
hyphens, max 19 chars". The sandbox name has no such documented cap; this is
the workspace, which here is one per tenant.

A tenant namespace is `user-<guid>-claws`, and an RHDP guid is 5 characters, so
the usual name is `user-c58b8-claws` -- 16 characters, three to spare. That is
a near miss, not a safe margin: a 9-character guid overflows it, and this repo
has no control over how long a guid is.

So the name is DERIVED, never assumed:

  <= 19 chars   use the namespace itself, so the Console shows a name a human
                recognises and `oc get ns` matches it one-for-one
  >  19 chars   `<first 10 of the namespace>-<8 hex of its sha256>`, exactly 19

The long form is deterministic (the same namespace always yields the same
workspace, across resyncs and across tenants) and collision-resistant, so the
mapping is stable without a lookup. It is NOT silently truncated: a plain
`trunc 19` would map `user-averylongguid-claws` and `user-averylongguid-dev` to
the same workspace and merge two tenants' sandboxes into one page, which is the
exact class of silent failure this repo keeps paying for. The hook prints the
mapping, and the anchor ConfigMap records it so a human can map back.
*/}}
{{- define "openshellTenant.workspace" -}}
{{- $ns := include "openshellTenant.ns" . -}}
{{- if .Values.tenant.workspaceName -}}
{{- .Values.tenant.workspaceName -}}
{{- else if le (len $ns) 19 -}}
{{- $ns -}}
{{- else -}}
{{- printf "%s-%s" (trunc 10 $ns) (sha256sum $ns | trunc 8) -}}
{{- end -}}
{{- end -}}

{{/*
The gateway endpoint the CLI registers. Plaintext gRPC on purpose: the gateway
has no Route, is fenced by a NetworkPolicy, and never leaves the cluster.
*/}}
{{- define "openshellTenant.gatewayURL" -}}
{{- printf "http://%s.%s.svc.cluster.local:%v" .Values.openshell.gatewayService .Values.openshell.namespace .Values.openshell.gatewayPort -}}
{{- end -}}

{{/*
The MaaS gateway host the policy allowlists.

MIRRORS tenant/templates/_helpers.tpl's `tenant.maasGatewayHost` ON PURPOSE,
and the tenant chart forwards its resolved value into maas.gatewayHost -- so in
the GitOps path this helper just returns what the tenant chart already decided,
and the two cannot drift. The cluster.appsDomain fallback is for rendering this
chart on its own.

If the policy named a different host than the agent config's baseUrl, the agent
would be configured to call a model it is forbidden to reach: the sandbox comes
up, the config looks right, and every turn dies at connect().
*/}}
{{- define "openshellTenant.maasHost" -}}
{{- if .Values.maas.gatewayHost -}}
{{- .Values.maas.gatewayHost -}}
{{- else -}}
{{- printf "maas.%s" (required "set cluster.appsDomain or maas.gatewayHost" .Values.cluster.appsDomain) -}}
{{- end -}}
{{- end -}}

{{/*
The agent's OpenAI-compatible base URL -- and a GUARD that it names the host
the policy allows.

THESE TWO MUST BE THE SAME HOST OR THE SANDBOX IS BORN BROKEN. The policy
allowlists openshellTenant.maasHost; the agent config's baseUrl is what OpenClaw
actually dials. If they differ, every symptom points the wrong way: the sandbox
reaches Ready, the policy looks correct, the config looks correct, and every
single turn dies inside the supervisor at connect() with no mention of a model.

So: an unset maas.apiBase is DERIVED from the same helper, and a set one is
CHECKED against it. A mismatch fails the render -- which is the one place this
can still be made loud, because at run time it is indistinguishable from the
model being down.
*/}}
{{- define "openshellTenant.apiBase" -}}
{{- $host := include "openshellTenant.maasHost" . -}}
{{- if .Values.maas.apiBase -}}
{{- $given := .Values.maas.apiBase | trimPrefix "https://" | trimPrefix "http://" | splitList "/" | first -}}
{{- if ne $given $host -}}
{{- fail (printf "maas.apiBase names host %q but the sandbox policy allows only %q. The agent would be configured to reach a model it is forbidden to connect to, and the failure would surface as a dead turn rather than a config error. Set maas.gatewayHost to %q, or point maas.apiBase at %q." $given $host $given $host) -}}
{{- end -}}
{{- .Values.maas.apiBase -}}
{{- else -}}
{{- printf "https://%s/v1" $host -}}
{{- end -}}
{{- end -}}

{{/*
The public host of this tenant's sandboxed OpenClaw Console.

ONE DNS LABEL, AND THAT IS NOT COSMETIC. The default ingress wildcard
certificate covers `*.apps.<domain>`, which matches ONE label only -- so a
two-label host such as `<ws>--<sb>--ui.openshell.apps.<domain>` is served but
every browser marks it Not Secure. That was measured: the same Route under a
single-label host verified clean with no extra certificate work, no pkiInitJob
and no certManager, which is why this chart needs none of them.

Capped at 63 characters because a DNS-1123 label is, and a tenant namespace can
already be 63 on its own.
*/}}
{{- define "openshellTenant.consoleHost" -}}
{{- if .Values.console.host -}}
{{- .Values.console.host -}}
{{- else -}}
{{- $label := printf "%s-claw" (include "openshellTenant.ns" .) | trunc 63 | trimSuffix "-" -}}
{{- printf "%s.%s" $label (required "set cluster.appsDomain or console.host" .Values.cluster.appsDomain) -}}
{{- end -}}
{{- end -}}

{{/*
The MLflow collector host the policy allowlists -- DERIVED FROM THE ENDPOINT THE
AGENT ACTUALLY DIALS, for the same reason as openshellTenant.apiBase.

ADR A15 applies here exactly as it does to the model: the policy allowlists a
host and port, and tracing.endpoint is what the exporter actually connects to.
Two places, one truth. If they differ the agent answers happily and every span
dies at connect(), which looks like a collector problem and is not one.

So both are PARSED OUT of tracing.endpoint rather than configured twice. There
is no third place to keep in step: unlike the seat, the sandbox needs no
NetworkPolicy, because a workload pod's egress is entirely mediated by its
supervisor -- see tracing in values.yaml for the measurement.
*/}}
{{- define "openshellTenant.collectorHost" -}}
{{- $url := required "set tracing.endpoint when tracing.enabled" .Values.tracing.endpoint -}}
{{- $hostPort := $url | trimPrefix "https://" | trimPrefix "http://" | splitList "/" | first -}}
{{- splitList ":" $hostPort | first -}}
{{- end -}}

{{/*
The collector's port, parsed from the same endpoint. Defaults to 4318 because
that is the OTLP http/protobuf port and the endpoint is required to be one.
*/}}
{{- define "openshellTenant.collectorPort" -}}
{{- $hostPort := .Values.tracing.endpoint | trimPrefix "https://" | trimPrefix "http://" | splitList "/" | first -}}
{{- $parts := splitList ":" $hostPort -}}
{{- if gt (len $parts) 1 -}}
{{- index $parts 1 -}}
{{- else -}}
4318
{{- end -}}
{{- end -}}
