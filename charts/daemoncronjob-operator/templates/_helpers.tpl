{{- define "daemoncronjob-operator.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "daemoncronjob-operator.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name (include "daemoncronjob-operator.name" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "daemoncronjob-operator.chart" -}}
{{- printf "%s-%s" .Chart.Name (.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-") }}
{{- end }}

{{- define "daemoncronjob-operator.namespace" -}}
{{- default .Release.Namespace }}
{{- end }}

{{- define "daemoncronjob-operator.webhookFQDN" -}}
{{- printf "http://%s-webhook.%s.svc.cluster.local:%v%v" (include "daemoncronjob-operator.fullname" .) (include "daemoncronjob-operator.namespace" .) (int .Values.webhook.port) .Values.webhook.path }}
{{- end }}

{{- define "daemoncronjob-operator.labels" -}}
helm.sh/chart: {{ include "daemoncronjob-operator.chart" . }}
app.kubernetes.io/name: {{ include "daemoncronjob-operator.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "daemoncronjob-operator.compositeWebhookTimeout" -}}
{{- .Values.compositeController.syncWebhookTimeout | default "45s" -}}
{{- end }}
