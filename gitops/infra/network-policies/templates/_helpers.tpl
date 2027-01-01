{{- define "np.enforced" -}}{{ has . $.Values.enforcedNamespaces }}{{- end -}}
