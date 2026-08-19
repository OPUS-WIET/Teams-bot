{{/*
Expand the name of the chart.
*/}}
{{- define "teams-agent.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some K8s name fields are limited to this.
*/}}
{{- define "teams-agent.fullname" -}}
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
Chart name and version label.
*/}}
{{- define "teams-agent.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels — applied to every resource the chart creates.
*/}}
{{- define "teams-agent.labels" -}}
helm.sh/chart: {{ include "teams-agent.chart" . }}
{{ include "teams-agent.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels — stable across upgrades. Must be a subset of
teams-agent.labels and must NOT include version or release-name
labels (which would prevent the StatefulSet from matching old pods).
*/}}
{{- define "teams-agent.selectorLabels" -}}
app.kubernetes.io/name: {{ include "teams-agent.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app: teams-agent
{{- end }}

{{/*
Per-pair label. Useful for Service selectors and NetworkPolicy later.
*/}}
{{- define "teams-agent.pairLabel" -}}
app.kubernetes.io/component: teams-pair
{{- end }}

{{/*
Namespace helper. The chart may either create a new namespace or
expect one to exist.
*/}}
{{- define "teams-agent.namespace" -}}
{{- default "teams-agent" .Values.namespace.name }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "teams-agent.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "teams-agent.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}