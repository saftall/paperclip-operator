#!/usr/bin/env bash
# Fork-only evidence helper, never part of a pull request.
# Usage: crash.sh <variant: prev|fix> <out-dir>
# Runs on a throwaway kind cluster in GitHub Actions. The operator loses the
# right to write Instance status, the Instance is suspended and then resumed.
# Records which of the server, the backup CronJob and the database starts first.
set -uo pipefail
variant="$1"
out="$2"
mkdir -p "$out"
s="$out/summary.txt"
: > "$s"
fail=0

kubectl create ns crash > /dev/null
kubectl version | tee -a "$s"
cat <<'YAML' | kubectl apply -f -
apiVersion: paperclip.inc/v1alpha1
kind: Instance
metadata: {name: c, namespace: crash}
spec:
  image: {repository: ghcr.io/paperclipai/paperclip, tag: sha-244a5b8}
  database:
    mode: managed
    managed: {storageSize: 1Gi, suspendPolicy: scale-to-zero}
  storage: {persistence: {enabled: true, size: 1Gi}}
  backup: {schedule: "0 3 * * *", s3: {bucket: backups}}
YAML

j() { kubectl get "$1" "$2" -n crash -o jsonpath="$3" 2> /dev/null; }
reason() { j instance c '{.status.conditions[?(@.type=="DatabaseReady")].reason}'; }
state() {
  echo "server.replicas=$(j sts c '{.spec.replicas}') backup.suspend=$(j cronjob c-db-backup '{.spec.suspend}') db.replicas=$(j sts c-db '{.spec.replicas}') db.ready=$(j sts c-db '{.status.readyReplicas}') DatabaseReady.reason=$(reason)"
}

for _ in $(seq 1 150); do
  [ "$(j sts c-db '{.status.readyReplicas}')" = 1 ] && break
  sleep 2
done
sleep 5
echo "running:   $(state)" >> "$s"

role=$(kubectl get clusterrole -o name | grep 'paperclip-operator.*manager-role' | head -1)
kubectl get "$role" -o json \
  | jq '.rules |= map(if ((.resources // []) | index("instances/status")) then .resources -= ["instances/status"] else . end)' \
  | kubectl replace -f - > /dev/null
sa=$(kubectl get sa -n paperclip-operator-system -o name | grep controller-manager | cut -d/ -f2)
echo "operator may update instances/status: $(kubectl auth can-i update instances.paperclip.inc --subresource=status -n crash --as="system:serviceaccount:paperclip-operator-system:$sa" 2> /dev/null)" >> "$s"

kubectl patch instance c -n crash --type merge -p '{"spec":{"suspended":true}}' > /dev/null
for _ in $(seq 1 90); do
  [ "$(j sts c-db '{.spec.replicas}')" = 0 ] && ! kubectl get pod c-db-0 -n crash > /dev/null 2>&1 && break
  sleep 1
done
sleep 3
echo "suspended: $(state)" >> "$s"
[ "$(j sts c-db '{.spec.replicas}')" = 0 ] || fail=1
[ "$(reason)" = DatabaseProvisioned ] || fail=1

kubectl patch instance c -n crash --type merge -p '{"spec":{"suspended":false}}' > /dev/null
t0=$(date +%s%N)
server=""
backup=""
db=""
while [ $((($(date +%s%N) - t0) / 1000000000)) -lt 150 ]; do
  row=$(kubectl get sts,cronjob -n crash -o json | jq -r '[
    (.items[] | select(.kind == "StatefulSet" and .metadata.name == "c") | .spec.replicas),
    (.items[] | select(.kind == "CronJob") | (.spec.suspend // false)),
    (.items[] | select(.kind == "StatefulSet" and .metadata.name == "c-db") | (.status.readyReplicas // 0))] | @tsv')
  ms=$((($(date +%s%N) - t0) / 1000000))
  read -r a b c <<< "$row"
  echo "$ms server.replicas=$a backup.suspend=$b db.ready=$c" >> "$out/samples.txt"
  [ -z "$server" ] && [ "$a" != 0 ] && server=$ms
  [ -z "$backup" ] && [ "$b" = false ] && backup=$ms
  [ -z "$db" ] && [ "$c" = 1 ] && db=$ms
  [ -n "$server" ] && [ -n "$backup" ] && [ -n "$db" ] && break
  sleep 0.2
done
echo "after the resume, first seen (ms): database ready ${db:-never} | server above zero ${server:-never} | backup schedule released ${backup:-never}" >> "$s"
if [ -n "$db" ] && [ -n "$server" ] && [ -n "$backup" ] && [ "$server" -ge "$db" ] && [ "$backup" -ge "$db" ]; then
  order=database-first
else
  order=server-or-backup-before-database
fi
echo "order: $order" >> "$s"
if [ "$variant" = fix ]; then
  [ "$order" = database-first ] || fail=1
else
  [ "$order" != database-first ] || fail=1
fi
sleep 3
echo "resumed:   $(state) annotations=$(j sts c-db '{.metadata.annotations}')" >> "$s"

# What a StatefulSet status says while the stopped pod is still shutting down.
cat <<'YAML' | kubectl apply -f - > /dev/null
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: slow, namespace: crash}
spec:
  replicas: 1
  serviceName: slow
  selector: {matchLabels: {app: slow}}
  template:
    metadata: {labels: {app: slow}}
    spec:
      terminationGracePeriodSeconds: 25
      containers:
        - name: c
          image: busybox:1.37
          command: [sh, -c, "trap '' TERM; while true; do sleep 1; done"]
YAML
kubectl rollout status sts/slow -n crash --timeout=120s > /dev/null
kubectl scale sts/slow -n crash --replicas=0 > /dev/null
sleep 3
kubectl scale sts/slow -n crash --replicas=1 > /dev/null
sleep 3
echo "StatefulSet scaled 1 -> 0 -> 1 while its pod shuts down: pod.deletionTimestamp=$(j pod slow-0 '{.metadata.deletionTimestamp}') generation=$(j sts slow '{.metadata.generation}') status=$(j sts slow '{.status}')" >> "$s"

echo "result: $([ $fail = 0 ] && echo as-expected || echo UNEXPECTED)" >> "$s"
cat "$s"
exit $fail
