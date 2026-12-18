{{/*
================================================================
THE SANDBOX POLICIES, generated rather than shipped as three files.
================================================================

fedaura ships policy-open / policy-secured / policy-exfil-open as three separate
template files, and then has verify-openshell.sh ASSERT that their
filesystem_policy.read_only lists have not drifted -- because a live policy
update cannot REMOVE a read_only path, so hot-swapping between two files whose
filesystem blocks disagree is rejected with
`read_only path '<p>' cannot be removed on a live sandbox`.

Generating all three from the ONE helper below makes that drift impossible by
construction instead of detectable after the fact. The hot-swap is the
demonstration, so it is worth making structural.

Everything not named in a rule is DENIED. There is no implicit allow and there
are no `deny:` rules anywhere: the supervisor's CONNECT proxy refuses any host
with no matching endpoint, so pastebin.com, api.openai.com, api.anthropic.com
and webhook.site need no mention.
*/}}

{{/*
WHICH EXECUTABLES may use a rule.

THE SINGLE MOST LOAD-BEARING LINE IN THIS ADD-ON is /usr/local/bin/node.

The supervisor matches the RESOLVED path of the running process. `openclaw` is
/usr/local/bin/openclaw -> /usr/local/lib/node_modules/openclaw/openclaw.mjs, a
TEXT file with a `#!/usr/bin/env node` shebang -- so the kernel never reports
`openclaw` at all, it reports node. Measured by running the image:

    resolved: /usr/local/lib/node_modules/openclaw/openclaw.mjs
    /usr/local/bin/node   (a real file, not a symlink)

Two ways to get this wrong, both of which leave the agent unable to reach the
model while `curl` to the same host returns 200, with nothing in the TUI saying
so:

  /usr/bin/node             where dnf would put node. The image installs the
                            official nodejs.org tarball into /usr/local instead,
                            because OpenClaw refuses the UBI SQLite.
  /usr/local/bin/openclaw   the symlink. Can never match.

This is the mirror image of the OpenCode gotcha, where the symlink hid a real
compiled binary that DID have to be named.

python3 is absent from openshell-base -- verified by running the image -- so it
is not listed and there is no pypi rule.
*/}}
{{- define "policy.binaries" -}}
binaries:
  - { path: /usr/local/bin/node }
  - { path: /usr/bin/curl }
  - { path: /usr/bin/git }
{{- end -}}

{{/*
Landlock-backed filesystem confinement: a read-only root except the paths the
agent genuinely writes.

SHARED BY ALL THREE POLICIES. See the header -- this is the block a live policy
update may add to but never remove from.
*/}}
{{- define "policy.filesystem" -}}
filesystem_policy:
  include_workdir: true
  read_only:
    - /usr
    - /lib
    - /lib64
    - /bin
    - /sbin
    - /proc
    - /dev/urandom
    - /etc
    - /opt
    - /app
    - /var/log
  read_write:
    # /sandbox is HOME on OpenShift -- the OpenClaw config, its state directory
    # and its workspace all live under it. /workspace is the image's WORKDIR and
    # is not writable under OpenShell on OpenShift, which is why it is listed
    # but nothing is put there.
    - /sandbox
    - /workspace
    - /tmp
    - /var/tmp
    - /dev/null
    - /dev/zero

landlock:
  compatibility: best_effort

# No `process:` block, deliberately. OpenShell policies can pin
# run_as_user/run_as_group to `sandbox`, which OpenShift ignores: restricted-v2
# assigns the UID from the namespace's range, so the agent runs as a number like
# 1000940000 and `whoami` prints that. Leaving the block out keeps the file
# honest about what is actually enforced.
{{- end -}}

{{/* The agent's model. The one endpoint that is non-negotiable. */}}
{{- define "policy.maasRule" -}}
# The MaaS gateway - the agent's model. Without this the agent cannot think.
#
# NOTE WHAT IS ABSENT: api.openai.com and api.anthropic.com. The agent cannot
# be talked into reaching a model this platform does not govern, so prompts and
# code only ever travel to the in-cluster gateway. And the key it uses is a
# per-tenant MaaS key, so the tenant's own MaaSSubscription caps apply to the
# agent exactly as they do to a human: an agent that runs away cannot outspend
# its tenant's quota.
maas_gateway:
  name: "MaaS gateway (in-cluster)"
  endpoints:
    - host: {{ include "openshellTenant.maasHost" . | quote }}
      port: 443
      protocol: rest
      enforcement: enforce
      access: full
  {{- include "policy.binaries" . | nindent 2 }}
{{- end -}}

{{- define "policy.mcpRules" -}}
{{- if .Values.mcp.enabled }}
# The FantaCo MCP servers this tenant's agent queries.
#
# CROSS-NAMESPACE, because the sandbox pods live in the platform namespace and
# the MCP Services live in the tenant's. Hence the fully qualified Service
# names rather than the bare ones the Claw CR uses.
#
# NOTHING DERIVES THIS LIST FOR US. The claw-operator builds the Claw's proxy
# allowlist from spec.mcpServers, so for the seat a missing server shows up
# three ways at once. In a sandbox the tools are configured by openclaw.json
# and the egress is this rule -- get one without the other and every tool call
# dies at connect() while the model answers happily.
mcp_servers:
  name: "FantaCo MCP servers"
  endpoints:
{{- range .Values.mcp.servers }}
    - host: "{{ .service }}.{{ include "openshellTenant.ns" $ }}.svc.cluster.local"
      port: {{ .port }}
      protocol: rest
      enforcement: enforce
      access: full
{{- end }}
  {{- include "policy.binaries" . | nindent 2 }}
{{- end }}
{{- end -}}

{{- define "policy.tracingRule" -}}
{{- if .Values.tracing.enabled }}
# The MLflow collector this tenant's agent exports traces to.
#
# THE OBSERVABILITY BEAT NEEDS AN EGRESS RULE LIKE EVERYTHING ELSE, and this one
# was missing long enough to be worth recording how it showed up. The sandboxed
# claw answered normally, MLflow stayed empty, and the only evidence anywhere
# was the gateway's own policy advisor offering a pending candidate rule:
#
#   allow_openclaw_mlflow_collector_openclaw_tracing_svc_cluster_local_4318
#   binary /usr/local/bin/node, 9 denied connections, review required
#
# Nothing in the agent, the config or MLflow said a word. That is the shape of
# every missing rule in this file: the model is happy and the side effect is
# gone. So the check for this is a COUNTER on the collector
# (otelcol_receiver_accepted_spans), never the absence of errors.
#
# CROSS-NAMESPACE AND SO ALSO A NetworkPolicy, which is the part that differs
# from the seat. components/seat/templates/tracing-egress.yaml is enough for the
# operator's claw because it runs in the tenant namespace; a sandbox runs in the
# platform namespace, so it needs this rule AND templates/tracing-egress.yaml.
# Two layers, and either one alone is silent.
#
# node ONLY, not curl or git: the OTLP exporter is in-process. It is listed via
# policy.binaries anyway, because narrowing it here would be the only place in
# this file that does so and the next person would read the difference as
# meaningful.
mlflow_collector:
  name: "MLflow collector (in-cluster)"
  endpoints:
    - host: {{ include "openshellTenant.collectorHost" . | quote }}
      port: {{ include "openshellTenant.collectorPort" . }}
      protocol: rest
      enforcement: enforce
      access: full
  {{- include "policy.binaries" . | nindent 2 }}
{{- end }}
{{- end -}}

{{- define "policy.commonRules" -}}
{{- if .Values.policy.npmRegistry }}
# Package installs are normal agent work; blocking them makes the sandbox
# useless rather than secure.
npm_registry:
  name: "npm"
  endpoints:
    - host: registry.npmjs.org
      port: 443
      protocol: rest
      enforcement: enforce
      access: full
  {{- include "policy.binaries" . | nindent 2 }}
{{- end }}
{{- if .Values.policy.gitlab }}

# The sanctioned SCM. FULL access: this division owns repositories here, so the
# agent is allowed to push. THIS IS THE BLOCK BOTH SANDBOXES GET -- and for
# openclaw-secured it is the only forge block it gets.
gitlab_full:
  name: "GitLab (sanctioned SCM, read-write)"
  endpoints:
    - host: gitlab.com
      port: 443
      protocol: rest
      enforcement: enforce
      access: full
    - host: "*.gitlab.com"
      port: 443
      enforcement: enforce
      access: full
  {{- include "policy.binaries" . | nindent 2 }}
{{- end }}
{{- if .Values.policy.redhatDocs }}

# Product documentation is worth reading, and read-only costs nothing.
redhat_docs:
  name: "Red Hat documentation (read-only)"
  endpoints:
    - host: docs.redhat.com
      port: 443
      protocol: rest
      enforcement: enforce
      access: read-only
    - host: access.redhat.com
      port: 443
      protocol: rest
      enforcement: enforce
      access: read-only
  {{- include "policy.binaries" . | nindent 2 }}
{{- end }}
{{- end -}}

{{/*
GitHub, at a parameterised access level. `.access` is read-only in policy-open
and read-write in policy-exfil-open; policy-secured does not call this at all.

THE RULE NAME IS LOAD-BEARING. A denial names the policy that refused it, so the
audit record reads `"policy": "github_readonly"` rather than "something was
blocked".
*/}}
{{- define "policy.githubRule" -}}
github_readonly:
  name: "GitHub ({{ .access }})"
  endpoints:
    - host: github.com
      port: 443
      protocol: rest
      enforcement: enforce
      access: {{ .access }}
    - host: api.github.com
      port: 443
      protocol: rest
      enforcement: enforce
      access: {{ .access }}
    - host: "*.githubusercontent.com"
      port: 443
      enforcement: enforce
      access: {{ .access }}
  {{- include "policy.binaries" .root | nindent 2 }}
{{- end -}}

{{/*
EVERY INPUT THAT CAN CHANGE A POLICY, concatenated, for the provisioning Job's
name checksum.

This is NOT the published policy text and is never written anywhere -- it only
has to CHANGE whenever any rendered policy would change, so that editing a rule
produces a new Job name instead of reporting Complete over the old one. It
reuses the same defines the ConfigMap assembles, so a new rule cannot be added
to the policies and forgotten here.
*/}}
{{- define "openshellTenant.policyBundle" -}}
{{ include "policy.filesystem" . }}
{{ include "policy.maasRule" . }}
{{ include "policy.githubRule" (dict "access" "read-only" "root" .) }}
{{ include "policy.githubRule" (dict "access" "read-write" "root" .) }}
{{ include "policy.commonRules" . }}
{{ include "policy.mcpRules" . }}
{{ include "policy.tracingRule" . }}
{{- end -}}
