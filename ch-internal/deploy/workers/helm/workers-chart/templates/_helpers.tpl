{{- define "clickgres-workers.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "clickgres-workers.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}


{{- define "clickgres-workers.common.selectorLabels" -}}
app.kubernetes.io/name: {{ include "clickgres-workers.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "clickgres-workers.common.labels" -}}
{{ include "clickgres-workers.common.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: {{ .Chart.Name }}
{{- end -}}

{{- define "component.labelKey" -}}
app.kubernetes.io/component
{{- end -}}

{{- define "clickgres-workers.common.annotations" -}}
clickgres-component-type: workers
{{- end }}


{{- define "serviceAccount.name" -}}
{{- if .Values.serviceAccount.nameOverride -}}
{{- .Values.serviceAccount.nameOverride -}}
{{- else -}}
clickgres-workers
{{- end -}}
{{- end -}}


{{- define "clickgres-workers.configSecretName" -}}
{{- if .Values.clickgresWorkers.configSecretNameOverride -}}
{{- .Values.clickgresWorkers.configSecretNameOverride -}}
{{- else -}}
clickgres-workers-env-secrets
{{- end -}}
{{- end -}}

{{- define "clickgres-workers.quotaConfigMapName" -}}
{{- if .Values.clickgresWorkers.quotaConfigMapNameOverride -}}
{{- .Values.clickgresWorkers.quotaConfigMapNameOverride -}}
{{- else -}}
clickgres-workers-quotas
{{- end -}}
{{- end -}}


{{/*
merge common.yaml with clickgresWorkers.config.env, clickgresWorkers.config.env wins on conflict.
*/}}
{{- define "clickgres-workers.env" -}}
{{- $common := index (.Files.Get "common.yaml" | fromYaml) "env" }}
{{- range $key, $value := merge (deepCopy (.Values.clickgresWorkers.config.env | default dict)) $common }}
- name: {{ $key }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}

{{- define "clickgres-workers.otelEnv" -}}
- name: NODE_IP
  valueFrom:
    fieldRef:
      fieldPath: status.hostIP
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: "http://$(NODE_IP):4318"
{{- end }}

{{- define "clickgres-workers.defaultQuotas" -}}
{{- index (index (.Files.Get "common.yaml" | fromYaml) "quotas") "defaultQuotas" | toYaml }}
{{- end }}
