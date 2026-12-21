#!/usr/bin/env bash
# Fork-only evidence helper, never part of a pull request.
# Usage: repro.sh <variant: base|fix> <out-dir>
# Needs a kind cluster with the operator under test deployed.
#
# A suspended Instance never starts the app, so only the postgres image is
# pulled. For each Instance the script scales the database StatefulSet the
# "wrong" way by hand and records, second by second, what the operator does.
set -uo pipefail

variant="$1"
out="$2"
mkdir -p "$out"
ns=repro
summary="$out/summary.txt"
: > "$summary"
fail=0

kubectl create ns "$ns" >/dev/null 2>&1 || true

instance() { # name extra-managed-fields
  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: paperclip.inc/v1alpha1
kind: Instance
metadata: {name: $1, namespace: $ns}
spec:
  image: {repository: ghcr.io/paperclipai/paperclip, tag: sha-244a5b8}
  suspended: true
  database:
    mode: managed
    managed: {storageSize: 1Gi$2}
  storage: {persistence: {enabled: true, size: 1Gi}}
EOF
}

spec_replicas() { kubectl get sts "$1-db" -n "$ns" -o jsonpath='{.spec.replicas}' 2>/dev/null; }
pod_phase() { kubectl get pod "$1-db-0" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo absent; }

timeline() { # name seconds file
  for i in $(seq 1 "$2"); do
    printf '%s t+%02ds spec.replicas=%s pod=%s\n' "$(date -u +%H:%M:%S)" "$i" "$(spec_replicas "$1")" "$(pod_phase "$1")" >> "$3"
    sleep 1
  done
}

# keep: no suspendPolicy (default). Expected on both trees: the database keeps
# running while suspended, and a manual scale to 0 is undone.
instance keep ""
for i in $(seq 1 180); do
  [ "$(kubectl get sts keep-db -n "$ns" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = "1" ] && break
  sleep 2
done
echo "== keep (no suspendPolicy), suspended=true: before manual scale: spec.replicas=$(spec_replicas keep) pod=$(pod_phase keep)" >> "$summary"
kubectl scale sts keep-db -n "$ns" --replicas=0 >/dev/null
timeline keep 30 "$out/keep-timeline.txt"
final_keep="$(spec_replicas keep)"
echo "   after 'kubectl scale --replicas=0' + 30s: spec.replicas=$final_keep pod=$(pod_phase keep)" >> "$summary"
[ "$final_keep" = "1" ] || fail=1

if [ "$variant" = fix ]; then
  # stop: suspendPolicy scale-to-zero. Expected: no database pod, and a manual
  # scale to 1 is undone; the PVC stays.
  instance stop ", suspendPolicy: scale-to-zero"
  sleep 20
  echo "== stop (suspendPolicy scale-to-zero), suspended=true: spec.replicas=$(spec_replicas stop) pod=$(pod_phase stop)" >> "$summary"
  [ "$(spec_replicas stop)" = "0" ] || fail=1
  uid="$(kubectl get pvc stop-db-data -n "$ns" -o jsonpath='{.metadata.uid}')"
  kubectl scale sts stop-db -n "$ns" --replicas=1 >/dev/null
  timeline stop 30 "$out/stop-timeline.txt"
  final_stop="$(spec_replicas stop)"
  echo "   after 'kubectl scale --replicas=1' + 30s: spec.replicas=$final_stop pod=$(pod_phase stop)" >> "$summary"
  [ "$final_stop" = "0" ] || fail=1
  [ "$(pod_phase stop)" = "absent" ] || fail=1
  echo "   database PVC uid unchanged: $([ "$uid" = "$(kubectl get pvc stop-db-data -n "$ns" -o jsonpath='{.metadata.uid}')" ] && echo yes || echo NO)" >> "$summary"
  echo "   DatabaseReady: $(kubectl get instance stop -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="DatabaseReady")].status} {.status.conditions[?(@.type=="DatabaseReady")].reason}')" >> "$summary"
  echo "   phase: $(kubectl get instance stop -n "$ns" -o jsonpath='{.status.phase}')" >> "$summary"
fi

{
  echo "== Instance events (reason, count, message)"
  kubectl get events -n "$ns" --field-selector involvedObject.kind=Instance \
    -o custom-columns=NAME:.involvedObject.name,REASON:.reason,COUNT:.count,MESSAGE:.message --no-headers | sort | uniq
} >> "$summary"

echo "result: $([ $fail = 0 ] && echo as-expected || echo UNEXPECTED)" >> "$summary"
cat "$summary"
exit $fail
