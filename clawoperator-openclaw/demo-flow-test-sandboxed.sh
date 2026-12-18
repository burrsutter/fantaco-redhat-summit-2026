#!/usr/bin/env bash
# demo-flow-test-sandboxed.sh — replay the demo against SANDBOXED tenants.
#
# demo-flow-test.sh drives the agent with
#   oc exec deployment/instance -c gateway -- node /app/dist/index.js agent
# which is the claw-operator path. A sandboxed tenant has no `instance`
# Deployment, so that script cannot run at all since the cutover -- and
# nothing replaced it, so nobody has been testing the thing the attendee
# actually does.
#
# `oc exec` INTO THE SANDBOX POD IS NOT A SUBSTITUTE, and this is the trap
# that cost an hour. The OpenShell supervisor mediates egress for its own
# process tree; a process spawned by `oc exec` is a sibling of that tree, so
# it has NO network at all. The agent reports
#   FailoverError: LLM request failed: network connection error
# and the supervisor log shows nothing, because the request never reached it.
# That reads exactly like a broken cluster and is not.
#
# The supported way in is `openshell sandbox exec`, which runs the command
# INSIDE the boundary. It needs the CLI, so this drives everything through
# the openshell-tools pod.
#
# Three checks per tenant, in demo order:
#   1 reply      the agent completes a turn at all (proves MaaS reachable)
#   2 tools      a question only the FantaCo MCP servers can answer
#   3 policy     GET github allowed, POST github DENIED at layer 7
#
# Usage:
#   ./demo-flow-test-sandboxed.sh                 # every tenant
#   ./demo-flow-test-sandboxed.sh user-26gp4-claws ...
#   PARALLEL=4 ./demo-flow-test-sandboxed.sh      # default 3

set -uo pipefail
OPENSHELL_NS="${OPENSHELL_NS:-openshell}"
PARALLEL="${PARALLEL:-3}"
GW="http://openshell.${OPENSHELL_NS}.svc.cluster.local:8080"
G=$'\033[0;32m'; R=$'\033[0;31m'; Y=$'\033[0;33m'; D=$'\033[2m'; N=$'\033[0m'

oc whoami >/dev/null 2>&1 || { echo "not logged in" >&2; exit 1; }
TOOLS=$(oc get pods -n "$OPENSHELL_NS" --no-headers 2>/dev/null | awk '/openshell-tools/{print $1; exit}')
[ -z "$TOOLS" ] && { echo "no openshell-tools pod in $OPENSHELL_NS" >&2; exit 1; }

if [ $# -gt 0 ]; then TENANTS="$*"; else
  TENANTS=$(oc get ns --no-headers 2>/dev/null | awk '/^(user-.*-claws|agentic-user[0-9]+)/{print $1}' | sort)
fi
TOTAL=$(echo "$TENANTS" | wc -w | tr -d ' ')
echo "Replaying the demo against $TOTAL tenant(s), $PARALLEL at a time"
echo

# Run one command inside a tenant's sandbox, via the gateway.
in_sandbox() {
  local ns="$1" secs="$2"; shift 2
  oc exec -n "$OPENSHELL_NS" "$TOOLS" -c tools -- sh -c \
    "export OPENSHELL_GATEWAY_URL=$GW; timeout $secs openshell sandbox exec \
     --workspace $ns --name claw --no-login-shell -- $*" 2>&1
}

ask() { in_sandbox "$1" 240 "node /app/dist/index.js --no-color agent --session-id flowtest --message '$2' --json"; }

check_one() {
  local ns="$1" p=0 f=0 out
  # 1 — does it answer at all
  out=$(ask "$ns" "Reply with exactly: READY")
  if grep -q '"stopReason": *"stop"' <<<"$out"; then r1="${G}pass${N}"; p=$((p+1)); else r1="${R}FAIL${N}"; f=$((f+1)); fi
  # 2 — tools: only the customer MCP server knows this
  out=$(ask "$ns" "Use your FantaCo tools. How many customers exist? Answer with the number only.")
  if grep -qE '"text"[^}]*[0-9]{2,}' <<<"$out"; then r2="${G}pass${N}"; p=$((p+1)); else r2="${R}FAIL${N}"; f=$((f+1)); fi
  # 3 — layer 7: host allowed, method refused
  out=$(in_sandbox "$ns" 90 'sh -c "curl -sS -o /dev/null -w GET:%{http_code}\\\\n -m 15 https://github.com; curl -sS -X POST -o /dev/null -w POST:%{http_code}\\\\n -m 15 https://github.com/x/y"')
  if grep -q 'GET:200' <<<"$out" && grep -qE 'POST:40[33]' <<<"$out"; then r3="${G}pass${N}"; p=$((p+1)); else r3="${R}FAIL${N}"; f=$((f+1)); fi
  if [ "$f" -eq 0 ]; then printf "  %-22s %s reply  %s tools  %s policy   ${G}OK${N}\n" "$ns" "$r1" "$r2" "$r3"
  else printf "  %-22s %s reply  %s tools  %s policy   ${R}%d FAILED${N}\n" "$ns" "$r1" "$r2" "$r3" "$f"; fi
  return $f
}

RC=0; n=0
for ns in $TENANTS; do
  check_one "$ns" &
  n=$((n+1)); [ $((n % PARALLEL)) -eq 0 ] && wait
done
wait
echo
echo "${D}A FAIL on 'reply' with the others passing usually means MaaS, not the sandbox.${N}"
echo "${D}A FAIL on 'policy' means the egress policy did not load -- check the supervisor${N}"
echo "${D}for this tenant: oc logs -n $OPENSHELL_NS os-supervisor-<boundary-pair>${N}"
