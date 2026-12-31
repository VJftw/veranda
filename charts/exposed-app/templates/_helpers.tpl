{{- define "exposed-app.name" -}}{{ required "name is required" .Values.name }}{{- end -}}
{{- define "exposed-app.subdomain" -}}{{ default (include "exposed-app.name" .) .Values.subdomain }}{{- end -}}
{{- define "exposed-app.host" -}}{{ printf "%s.%s" (include "exposed-app.subdomain" .) (required "domain is required" .Values.domain) }}{{- end -}}
