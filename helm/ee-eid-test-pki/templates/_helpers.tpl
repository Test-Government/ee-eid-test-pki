{{/*
Expand the name of the chart.
*/}}
{{- define "ee-eid-test-pki.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully qualified name: the release name when it contains the chart name, else <release>-<chart>.
*/}}
{{- define "ee-eid-test-pki.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "ee-eid-test-pki.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ee-eid-test-pki.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Common labels. The PKI has no version: the chart's is the only one there is.
*/}}
{{- define "ee-eid-test-pki.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "ee-eid-test-pki.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Labels of the helm test pod. Its name label is its own and it has none of the selector labels
as a pair: the Service never selects it.
*/}}
{{- define "ee-eid-test-pki.testLabels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ printf "%s-test" (include "ee-eid-test-pki.name" . | trunc 58 | trimSuffix "-") }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: test
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Labels of the CronJob that has the CRLs issued anew, of its Jobs and of their pods. As for the
helm test pod: a name label of their own, so the Service never selects them.
*/}}
{{- define "ee-eid-test-pki.crlReissueLabels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ printf "%s-crl" (include "ee-eid-test-pki.name" . | trunc 59 | trimSuffix "-") }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: crl-reissue
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Name of the ServiceAccount the pods run as.
*/}}
{{- define "ee-eid-test-pki.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "ee-eid-test-pki.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
The image reference: repository[:tag][@digest]. One of the two is required: no tag is guessed.
*/}}
{{- define "ee-eid-test-pki.image" -}}
{{- if not (or .Values.image.tag .Values.image.digest) -}}
{{- fail "image.tag or image.digest is required: the image has no version tags, so the chart has no default. Take a sha-<short commit> tag of ghcr.io/test-government/ee-eid-test-pki and, better, its digest: --set image.tag=sha-<short> --set image.digest=sha256:<digest>." -}}
{{- end -}}
{{- .Values.image.repository }}{{ with .Values.image.tag }}:{{ . }}{{ end }}{{ with .Values.image.digest }}@{{ . }}{{ end }}
{{- end }}

{{/*
The address of the Service inside the cluster on one of its ports.
Usage: include "ee-eid-test-pki.serviceUrl" (dict "root" $ "port" "http")
*/}}
{{- define "ee-eid-test-pki.serviceUrl" -}}
{{- printf "http://%s.%s.svc:%v" (include "ee-eid-test-pki.fullname" .root) .root.Release.Namespace (index .root.Values.service.ports .port | int64) -}}
{{- end }}

{{/*
PKI_HTTP_BASE and PKI_OCSP_BASE: what urls gives, else the Service's own address.
*/}}
{{- define "ee-eid-test-pki.httpBase" -}}
{{- .Values.urls.httpBase | default (include "ee-eid-test-pki.serviceUrl" (dict "root" . "port" "http")) | trimSuffix "/" -}}
{{- end }}
{{- define "ee-eid-test-pki.ocspBase" -}}
{{- .Values.urls.ocspBase | default (include "ee-eid-test-pki.serviceUrl" (dict "root" . "port" "ocsp")) | trimSuffix "/" -}}
{{- end }}

{{/*
The container's environment: what the chart owns first, then config under the image's own
variable names, then extraEnv, which may not name a variable set before it or a path the
chart mounts a volume at. The keys of config are listed here as well: one set to null is gone
from .Values.config and is still not extraEnv's to set.
*/}}
{{- define "ee-eid-test-pki.env" -}}
{{- $owned := dict "PKI_HTTP_BASE" "urls.httpBase" "PKI_OCSP_BASE" "urls.ocspBase" "PKI_OUT" "the chart (the volume is mounted at /pki/out)" "PKI_RUN" "the chart (the volume is mounted at /run/pki)" "PKI_DIR" "the image" "OCSP_SIGNER" "config.OCSP_SIGNER" -}}
- name: PKI_HTTP_BASE
  value: {{ include "ee-eid-test-pki.httpBase" . | quote }}
- name: PKI_OCSP_BASE
  value: {{ include "ee-eid-test-pki.ocspBase" . | quote }}
{{- range $name, $value := .Values.config }}
{{- $_ := set $owned $name (printf "config.%s" $name) }}
{{- if not (kindIs "invalid" $value) }}
- name: {{ $name }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}
{{- range .Values.extraEnv }}
{{- if hasKey $owned .name }}
{{- fail (printf "extraEnv must not set %s: that variable is set by %s. Change it there and remove it from extraEnv." .name (get $owned .name)) }}
{{- end }}
{{- end }}
{{- with .Values.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
The annotations of the PKI's pod: with metrics.podAnnotations.enabled the three a Prometheus
reads to find the metrics port, then podAnnotations, which win where they name the same key.
*/}}
{{- define "ee-eid-test-pki.podAnnotations" -}}
{{- $annotations := dict }}
{{- if .Values.metrics.podAnnotations.enabled }}
{{- $annotations = dict "prometheus.io/scrape" "true" "prometheus.io/port" "8083" "prometheus.io/path" "/metrics" }}
{{- end }}
{{- toYaml (merge (deepCopy .Values.podAnnotations) $annotations) }}
{{- end }}

{{/*
The pod-level security context of both pods. Everything but the ids is fixed: the Pod Security
"restricted" profile is not a default that values can weaken.
*/}}
{{- define "ee-eid-test-pki.podSecurityContext" -}}
runAsNonRoot: true
{{- with .Values.security.runAsUser }}
runAsUser: {{ . }}
{{- end }}
{{- with .Values.security.runAsGroup }}
runAsGroup: {{ . }}
{{- end }}
{{- with .Values.security.fsGroup }}
fsGroup: {{ . }}
{{- end }}
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{/*
The container-level security context of every container the chart runs.
*/}}
{{- define "ee-eid-test-pki.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
privileged: false
capabilities:
  drop:
    - ALL
{{- end }}

{{/*
A probe on the health path of the management port.
Usage: include "ee-eid-test-pki.probe" (dict "root" $ "probe" .Values.probes.liveness)
*/}}
{{- define "ee-eid-test-pki.probe" -}}
httpGet:
  path: {{ .root.Values.probes.path }}
  port: management
periodSeconds: {{ .probe.periodSeconds }}
timeoutSeconds: {{ .probe.timeoutSeconds }}
failureThreshold: {{ .probe.failureThreshold }}
{{- end }}
