{{- define "console.labels" -}}
demo.redhat.com/application: "openclaw-on-openshift"
app.kubernetes.io/part-of: openclaw-on-openshift
app.kubernetes.io/name: openshell-console
{{- end -}}

{{/*
What the BFF is pointed at.

grpc:// is a FIRST-CLASS mode, not a workaround: gateway_setup.go turns
grpc:// and http:// into a plaintext dial with TLS{Insecure:true}, and the
upstream chart ships ci/values-tls-disabled.yaml for exactly this gateway.
Because of it there is no openshell-client-tls CA to mount, and no
GATEWAY_CA_CERT to set -- the chart's own helpers REFUSE a plaintext URL
alongside a CA secret.
*/}}
{{- define "console.gatewayURL" -}}
{{- printf "grpc://%s.%s.svc.cluster.local:%d" .Values.openshell.gatewayService .Values.openshell.namespace (int .Values.openshell.gatewayPort) -}}
{{- end -}}
