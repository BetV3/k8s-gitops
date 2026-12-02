#!/usr/bin/env bash
# Storage red/green for the local-path StorageClass on one cluster (default: dev).
#   GREEN 1: exactly one default StorageClass, and it is local-path.
#   GREEN 2: a PVC that omits storageClassName binds (proves the default works).
#   GREEN 3: bytes written by one pod are read back, exactly, by a NEW pod after the first is deleted.
#   RED:     a pod forced onto a DIFFERENT node than the volume must NOT schedule. This is the
#            limitation of node-local storage; if it ever schedules, the class is not what we think.
# Runs in its own namespace and deletes it on exit, pass or fail.
#   usage: KUBECONFIG=~/.kube/config tests/storage_redgreen.sh
set -uo pipefail
NS=storage-test
ID="$$-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
IMG=docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
rc=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; rc=1; }
cleanup() { kubectl delete ns "$NS" --wait=false >/dev/null 2>&1; }
trap cleanup EXIT

pod() {  # name, node-selector-json-or-empty, command
  local name=$1 sel=$2 cmd=$3
  kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  restartPolicy: Never
  ${sel:+nodeSelector: $sel}
  containers:
    - name: c
      image: $IMG
      command: ["sh", "-c", "$cmd"]
      volumeMounts: [{name: data, mountPath: /data}]
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: proof}
EOF
}
wait_done() { kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$1" --timeout="${2:-120s}" >/dev/null 2>&1; }

echo "== GREEN 1: default StorageClass"
defaults=$(kubectl get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}')
n=$(echo "$defaults" | grep -c .)
[ "$n" = 1 ] && [ "$defaults" = local-path ] && pass "exactly one default: $defaults" || fail "defaults found ($n): $defaults"

kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: proof}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 16Mi}}
EOF

echo "== GREEN 2 + 3: write, delete the pod, read back with a new pod"
TOKEN="STORAGE_PERSISTED_$ID"
pod writer "" "echo $TOKEN > /data/proof.txt && sync && cat /data/proof.txt"
if wait_done writer 180s; then
  WNODE=$(kubectl -n "$NS" get pod writer -o jsonpath='{.spec.nodeName}')
  pv=$(kubectl -n "$NS" get pvc proof -o jsonpath='{.spec.volumeName}')
  sc=$(kubectl -n "$NS" get pvc proof -o jsonpath='{.spec.storageClassName}')
  [ "$(kubectl -n "$NS" get pvc proof -o jsonpath='{.status.phase}')" = Bound ] && pass "PVC Bound to $pv, class $sc (none requested), writer on $WNODE" || fail "PVC not Bound"
  kubectl -n "$NS" delete pod writer --wait=true >/dev/null
  pod reader "" "cat /data/proof.txt"
  if wait_done reader; then
    got=$(kubectl -n "$NS" logs reader)
    RNODE=$(kubectl -n "$NS" get pod reader -o jsonpath='{.spec.nodeName}')
    [ "$got" = "$TOKEN" ] && pass "new pod on $RNODE read the exact bytes back: $got" || fail "read back '$got', wanted '$TOKEN'"
  else fail "reader did not complete: $(kubectl -n "$NS" get pod reader -o jsonpath='{.status.phase}')"; fi
else
  fail "writer did not complete: $(kubectl -n "$NS" get pod writer -o jsonpath='{.status.phase}') $(kubectl -n "$NS" get events --no-headers 2>/dev/null | tail -2)"
  WNODE=""
fi

echo "== RED: a pod pinned to a different node must not schedule"
if [ -n "$WNODE" ]; then
  OTHER=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -vx "$WNODE" | head -1)
  pod elsewhere "{kubernetes.io/hostname: $OTHER}" "cat /data/proof.txt"
  sleep 20
  phase=$(kubectl -n "$NS" get pod elsewhere -o jsonpath='{.status.phase}')
  why=$(kubectl -n "$NS" get events --field-selector involvedObject.name=elsewhere,reason=FailedScheduling -o jsonpath='{.items[-1:].message}')
  if [ "$phase" = Pending ] && echo "$why" | grep -qE "volume node affinity|PersistentVolume's node affinity"; then
    pass "pinned to $OTHER, stays Pending: $why"
  else fail "pod pinned to $OTHER is '$phase' ($why). Node-local storage should refuse this."; fi
else fail "skipped: no writer node"; fi

echo; [ $rc = 0 ] && echo "STORAGE TEST: PASS" || echo "STORAGE TEST: FAIL"; exit $rc
