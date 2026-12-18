{{/*
Helpers for the platform OpenShell component.

The gateway chart collapses openshell.fullname to `openshell` for release name
`openshell` (its helper returns .Release.Name when the chart name is contained
in it), which is why the Service, the sandbox ServiceAccount and the JWT secret
can be named here without rendering the upstream chart.
*/}}

{{- define "openshell.labels" -}}
demo.redhat.com/application: "openclaw-on-openshift"
app.kubernetes.io/part-of: openclaw-on-openshift
app.kubernetes.io/name: openshell-platform
{{- end -}}

{{/* In-cluster address of the gateway. Not a Route: there is none. */}}
{{- define "openshell.gatewayURL" -}}
{{- printf "http://%s.%s.svc.cluster.local:%d" .Values.openshell.gatewayService .Values.openshell.namespace (int .Values.openshell.gatewayPort) -}}
{{- end -}}

{{/* Where the pinned CLI tarball comes from. */}}
{{- define "openshell.cliURL" -}}
{{- printf "https://github.com/NVIDIA/OpenShell/releases/download/v%s/openshell-x86_64-unknown-linux-musl.tar.gz" .Values.openshell.cliVersion -}}
{{- end -}}
