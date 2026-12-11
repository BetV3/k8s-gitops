#!/usr/bin/env bash
# Red/green for the draw.io MCP server on a cluster. Read-only except one throwaway probe pod per case, deleted after.
#   KUBECONFIG=~/.kube/config-prd TOKEN_FILE=~/drawio-mcp/token tests/drawio_mcp_redgreen.sh
# Cases (each must print PASS):
#   G1 through the ingress with the token: tools/list answers 200
#   R1 through the ingress without the token: 401
#   R2 wrong Host header: 403 (ALLOWED_HOSTS)
#   R3 a pod in another namespace cannot reach the pods directly (NetworkPolicy ingress)
#   R4 the server pod has no egress (NetworkPolicy egress): it cannot open a TCP connection to 1.1.1.1:443
#   G2 2 replicas Ready on 2 different nodes
set -uo pipefail
HOST=drawio-mcp.home.eramirez.dev
URL="http://$HOST/mcp"
NS=drawio-mcp
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
BODY='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
post() { curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST -H 'content-type: application/json' \
  -H 'accept: application/json, text/event-stream' "$@" -d "$BODY"; }

TOK=$(cat "${TOKEN_FILE:?set TOKEN_FILE}")
c=$(post -H "Authorization: Bearer $TOK" "$URL"); [ "$c" = 200 ] && pass "G1 token via ingress -> 200" || fail "G1 token via ingress -> $c"
c=$(post "$URL"); [ "$c" = 401 ] && pass "R1 no token -> 401" || fail "R1 no token -> $c"
IP=$(getent hosts $HOST | awk '{print $1}')
c=$(post -H "Authorization: Bearer $TOK" -H "Host: evil.example" "http://$IP/mcp")
# traefik itself answers 404 for an unknown Host; either way the server is not reached
case "$c" in 403|404) pass "R2 wrong Host -> $c";; *) fail "R2 wrong Host -> $c";; esac
unset TOK

POD_IP=$(kubectl -n $NS get pod -l app=drawio-mcp -o jsonpath='{.items[0].status.podIP}')
P=probe-$$-$RANDOM
kubectl -n default run $P --image=busybox:1.36 --restart=Never --command -- \
  sh -c "nc -z -w 3 $POD_IP 3001 && echo REACHED || echo BLOCKED" >/dev/null
kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/$P --timeout=60s >/dev/null 2>&1
out=$(kubectl -n default logs $P 2>/dev/null); kubectl -n default delete pod $P --wait=false >/dev/null 2>&1
[ "$out" = BLOCKED ] && pass "R3 other-namespace pod -> pod:3001 blocked" || fail "R3 other-namespace pod -> pod:3001: '$out'"

SRV=$(kubectl -n $NS get pod -l app=drawio-mcp -o jsonpath='{.items[0].metadata.name}')
out=$(kubectl -n $NS exec $SRV -- node -e '
const s=require("net").connect({host:"1.1.1.1",port:443,timeout:4000});
s.on("connect",()=>{console.log("CONNECTED");process.exit(0)});
s.on("timeout",()=>{console.log("BLOCKED");process.exit(0)});
s.on("error",e=>{console.log("BLOCKED "+e.code);process.exit(0)});' 2>&1)
case "$out" in BLOCKED*) pass "R4 server egress blocked ($out)";; *) fail "R4 server egress: '$out'";; esac

ready=$(kubectl -n $NS get deploy drawio-mcp -o jsonpath='{.status.readyReplicas}')
nodes=$(kubectl -n $NS get pod -l app=drawio-mcp -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)
[ "${ready:-0}" = 2 ] && [ "$nodes" = 2 ] && pass "G2 2/2 Ready on $nodes nodes" || fail "G2 ready=$ready nodes=$nodes"

[ $RC = 0 ] && echo "DRAWIO-MCP: PASS" || echo "DRAWIO-MCP: FAIL"
exit $RC
