{{/* Un seul backend prêt, indépendamment de l'ordre ou du nombre de slices IPv4/IPv6. */}}
{{- define "litmus.backend" -}}
{{- $pods := list -}}
{{- range $slice := .slices -}}
  {{- $labels := $slice.metadata.labels | default dict -}}
  {{- if eq (index $labels "kubernetes.io/service-name") $.service -}}
    {{- range $ep := $slice.endpoints -}}
      {{- $ref := $ep.targetRef | default dict -}}
      {{- $status := $ep.conditions | default dict -}}
      {{- if and (eq $ref.kind "Pod") $ref.name (eq (default $.namespace $ref.namespace) $.namespace) (eq $status.ready true) (not $status.terminating) -}}
        {{- $pods = append $pods $ref.name -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- if not $pods }}{{ fail (printf "Aucun pod Ready pour %s/%s. Vérifier les EndpointSlices et --dry-run=server." .namespace .service) }}{{ end -}}
{{- first (sortAlpha (uniq $pods)) -}}
{{- end -}}

{{- define "litmus.targetPods" -}}
{{- $t := . -}}
{{- if eq $t.mode "service" -}}
  {{- $ns := required "target.namespace obligatoire" $t.namespace -}}
  {{- $svc := required "target.service obligatoire" $t.service -}}
  {{- $result := lookup "discovery.k8s.io/v1" "EndpointSlice" $ns "" -}}
  {{- $name := include "litmus.backend" (dict "service" $svc "namespace" $ns "slices" $result.items) -}}
  {{- $pod := lookup "v1" "Pod" $ns $name -}}
  {{- if or (not $pod) $pod.metadata.deletionTimestamp }}{{ fail "Pod absent ou en cours de suppression" }}{{ end -}}
  {{- range $key, $value := $t.labels -}}
    {{- if ne (index ($pod.metadata.labels | default dict) $key) (toString $value) }}{{ fail (printf "Le pod %s ne correspond pas à target.labels" $name) }}{{ end -}}
  {{- end -}}
  {{- $name -}}
{{- else if eq $t.mode "explicit" -}}
  {{- if not (kindIs "slice" $t.pods) }}{{ fail "target.pods doit être une liste" }}{{ end -}}
  {{- if not $t.pods }}{{ fail "target.pods vide" }}{{ end -}}
  {{- range $name := $t.pods -}}
    {{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" $name) }}{{ fail "Nom de pod invalide" }}{{ end -}}
  {{- end -}}
  {{- join "," (uniq $t.pods) -}}
{{- else if ne $t.mode "label" -}}
  {{- fail "target.mode doit être label, explicit ou service" -}}
{{- end -}}
{{- end -}}

{{/* Les labels spécifiques priment, sans mutation des autres ressources. */}}
{{- define "litmus.labels" -}}
{{- $all := mergeOverwrite (deepCopy .base) .common .extra -}}
{{- range $k, $v := $all -}}
  {{- if and $.runner (has $k (list "app" "chaosUID" "app.kubernetes.io/component" "app.kubernetes.io/part-of")) -}}
    {{- fail (printf "Label runner réservé : %s" $k) -}}
  {{- end -}}
  {{- $_ := set $all $k (toString $v) -}}
{{- end -}}
{{- toYaml $all -}}
{{- end -}}

{{/* Conserver l'ordre des variables source et interdire un contournement du mode. */}}
{{- define "litmus.env" -}}
{{- $out := list -}}
{{- $remaining := deepCopy .overrides -}}
{{- range $item := .original -}}
  {{- if eq $item.name "TARGET_PODS" }}{{ fail "TARGET_PODS doit être piloté par target.mode" }}{{ end -}}
  {{- if hasKey $remaining $item.name -}}
    {{- $_ := set $item "value" (toString (get $remaining $item.name)) -}}
    {{- $_ := unset $remaining $item.name -}}
  {{- end -}}
  {{- if and (eq $item.name "TOTAL_CHAOS_DURATION") (not (regexMatch "^([1-9]|[1-9][0-9]|1[01][0-9]|120)$" $item.value)) -}}
    {{- fail "Durée hors limites du lab (1 à 120 s)" -}}
  {{- end -}}
  {{- $out = append $out $item -}}
{{- end -}}
{{- if hasKey $remaining "TARGET_PODS" }}{{ fail "Utiliser target.mode pour TARGET_PODS" }}{{ end -}}
{{- range $k, $v := $remaining -}}
  {{- $out = append $out (dict "name" $k "value" (toString $v)) -}}
{{- end -}}
{{- if .pods }}{{ $out = append $out (dict "name" "TARGET_PODS" "value" .pods) }}{{ end -}}
{{- toYaml $out -}}
{{- end -}}
