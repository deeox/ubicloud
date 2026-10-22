{{- define "clickgres-api.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "clickgres-api.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}


{{- define "clickgres-api.common.selectorLabels" -}}
app.kubernetes.io/name: {{ include "clickgres-api.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "clickgres-api.common.labels" -}}
{{ include "clickgres-api.common.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: {{ .Chart.Name }}
{{- end -}}

{{- define "component.labelKey" -}}
app.kubernetes.io/component
{{- end -}}

{{- define "clickgres-api.common.annotations" -}}
{{- end }}


{{- define "serviceAccount.name" -}}
{{- if .Values.serviceAccount.nameOverride -}}
{{- .Values.serviceAccount.nameOverride -}}
{{- else -}}
clickgres-api
{{- end -}}
{{- end -}}


{{- define "clickgres-api.configSecretName" -}}
{{- if .Values.clickgresApi.configSecretNameOverride -}}
{{- .Values.clickgresApi.configSecretNameOverride -}}
{{- else -}}
clickgres-api-env-secrets
{{- end -}}
{{- end -}}

{{- define "clickgres-api.quotaConfigMapName" -}}
{{- if .Values.clickgresApi.quotaConfigMapNameOverride -}}
{{- .Values.clickgresApi.quotaConfigMapNameOverride -}}
{{- else -}}
clickgres-api-quotas
{{- end -}}
{{- end -}}


{{- define "clickgres-api.setupSecretName" -}}
{{- if .Values.clickgresApi.setupSecretNameOverride -}}
{{- .Values.clickgresApi.setupSecretNameOverride -}}
{{- else -}}
clickgres-api-setup
{{- end -}}
{{- end -}}

{{/*
merge common.yaml with clickgresApi.config.env, clickgresApi.config.env
wins on conflict.
*/}}
{{- define "clickgres-api.env" -}}
{{- $common := index (.Files.Get "common.yaml" | fromYaml) "env" }}
{{- range $key, $value := merge (deepCopy (.Values.clickgresApi.config.env | default dict)) $common }}
- name: {{ $key }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}

{{- define "clickgres-api.otelEnv" -}}
- name: NODE_IP
  valueFrom:
    fieldRef:
      fieldPath: status.hostIP
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: "http://$(NODE_IP):4318"
{{- end }}

{{- define "clickgres-api.defaultQuotas" -}}
{{- index (index (.Files.Get "common.yaml" | fromYaml) "quotas") "defaultQuotas" | toYaml }}
{{- end }}
