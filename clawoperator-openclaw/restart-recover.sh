#!/usr/bin/env bash
# restart-recover.sh — put a sandboxed cluster back together after a stop/start.
#
# An RHDP cluster that is stopped and restarted does NOT come back as it was,
# and none of the damage announces itself. Measured on cluster-fvmhh and again
# on rzb4m:
#
#  1 EVERY SANDBOX IS SUSPENDED. The pods went with the nodes and the
#    agent-sandbox operator does not recreate them -- the CR sits at
#    Suspended=True(PodTerminated) / Ready=False(SandboxSuspended) for ever.
#    The provisioning hook will not help either: it sees the CR exists and
#    skips creation. The CR has to be deleted so the hook rebuilds it.
#
#  2 HOOK JOBS FROM BEFORE THE RESTART BLOCK THE NEXT SYNC. Argo's
#    BeforeHookCreation waits for the old Job to be deleted, and a Job whose
#    pod died with the node can sit Terminating indefinitely. The Application
#    then reports "waiting for deletion of hook ..." and never progresses.
#
#  3 THE BROKER LOSES ITS POOL. routes.csv lives on an emptyDir inside the
#    pod, so a rolled broker comes back with whatever was baked into the
#    image. The DB still has the routes, but /admin/reload and /admin/reset
#    both fail with ENOENT until the file is put back. components/broker-
#    refresh writes a broker-routes ConfigMap for exactly this -- restore
#    from there, into EVERY replica.
#
# Safe to re-run. Touches only this cluster.
#
#   ./restart-recover.sh            # repair
#   ./restart-recover.sh --check    # report, change nothing

set -uo pipefail
MODE="${1:-repair}"
OS_NS="${OPENSHELL_NS:-openshell}"
BK_NS="${BROKER_NS:-session-broker}"
G=$'\033[0;32m'; R=$'\033[0;31m'; Y=$'\033[0;33m'; D=$'\033[2m'; N=$'\033[0m'
ok(){ echo "  ${G}✓${N} $*"; }; bad(){ echo "  ${R}✗${N} $*"; }; warn(){ echo "  ${Y}!${N} $*"; }
oc whoami >/dev/null 2>&1 || { echo "not logged in" >&2; exit 1; }

echo "── sandboxes ──────────────────────────────────────"
# START THEM. DO NOT DELETE AND REPROVISION THEM.
#
# The gateway's SQLite survives a cluster restart intact -- every workspace
# and every sandbox is still there -- but it records them as Stopped, so it
# creates the Kubernetes CR with .spec.operatingMode: Suspended and the
# controller correctly deletes the pod:
#
#   "Deleting Pod because .Spec.OperatingMode is Suspended"
#
# Nothing is broken. They need starting, and that is one call each, about
# 30 seconds, NON-DESTRUCTIVE -- the workspace PVC is retained, so the
# attendee's conversation, skills and config all survive.
#
# The first version of this script deleted the CRs and forced 30 full
# reprovisions instead. That was slower, it threw away every attendee's
# workspace, and it did not even work: the hooks re-suspend a sandbox as
# part of reprovisioning, so they fought the starts and readiness never
# climbed past 7 of 30. ASK THE GATEWAY what state it thinks things are in
# before assuming Kubernetes is the source of truth -- `openshell sandbox
# list` said "Stopped" the first time it was asked.
TOOLS=$(oc get pods -n "$OS_NS" --no-headers 2>/dev/null | awk '/openshell-tools/{print $1; exit}')
if [ -z "$TOOLS" ]; then bad "no openshell-tools pod; cannot reach the gateway CLI"; else
  STOPPED=$(oc exec -n "$OS_NS" "$TOOLS" -c tools -- sh -c \
    "export OPENSHELL_GATEWAY_URL=$GW; for w in \$(openshell workspace list 2>/dev/null | tail -n +2 | awk '/claws|agentic/{print \$1}'); do \
       openshell sandbox list --workspace \$w 2>/dev/null | tail -n +2 | awk -v w=\$w '\$2!=\"Ready\"{print w}'; done" 2>/dev/null | sort -u)
  SC=$(echo "$STOPPED" | grep -c . || true)
  if [ "${SC:-0}" -eq 0 ]; then ok "every sandbox the gateway knows is Ready"; else
    warn "$SC sandbox(es) not Ready"
    if [ "$MODE" = repair ]; then
      for w in $STOPPED; do
        oc exec -n "$OS_NS" "$TOOLS" -c tools -- sh -c \
          "export OPENSHELL_GATEWAY_URL=$GW; openshell sandbox start --workspace $w claw" >/dev/null 2>&1
      done
      ok "started $SC sandbox(es) -- workspaces preserved"
    fi
  fi
fi

echo "── stale provisioning hooks ───────────────────────"
STALE=$(oc get jobs -A --no-headers 2>/dev/null | awk '$2 ~ /openshell-tenant/ && $3 !~ /1\/1/ {print $1"/"$2}')
SC=$(echo "$STALE" | grep -c . || true)
if [ "${SC:-0}" -eq 0 ]; then ok "no stale hook Jobs"; else
  warn "$SC hook Job(s) not Complete"
  if [ "$MODE" = repair ]; then
    for j in $STALE; do
      ns=${j%%/*}; name=${j##*/}
      oc delete pod -n "$ns" -l job-name="$name" --force --grace-period=0 >/dev/null 2>&1
      oc patch job "$name" -n "$ns" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
      oc delete job "$name" -n "$ns" --wait=false >/dev/null 2>&1
    done
    ok "cleared $SC stale hook Job(s)"
  fi
fi

# A FORCED SYNC, NOT A REFRESH, AND NOT AN APPLICATION DELETE.
#
# The sandbox is built by a PostSync HOOK, and it is not an Argo resource --
# so Argo has no idea it is missing. Every cheaper thing fails for that one
# reason:
#
#   refresh=hard   recomputes the diff. There is no diff: every RESOURCE
#                  still matches git. Nothing runs.
#   delete the App and let the parent recreate it   the new Application comes
#                  up Synced/Healthy with phase: None -- Argo compares, finds
#                  nothing to do, and never syncs, so the hook never fires.
#                  Thirty green Applications, zero agents.
#
# Only an explicit operation with syncStrategy.hook makes Argo run the hooks
# against resources that already match. Measured on rzb4m: refresh and
# recreate both left 0/30 sandboxes; forcing the operation produced hook
# Jobs within seconds.
#
# It can still park at "waiting for healthy state of ..." if the tenant's
# console proxy has not come back yet -- that is a wave gate, not a failure.
# Give the cluster a few minutes after a restart before running this.
# ONLY IF A TENANT HAS NO SANDBOX AT ALL. A sandbox that merely needs
# starting is handled above; re-syncing it here would spawn a hook that
# re-suspends it and undo the start. Measured: with 30 hooks running, every
# start was reverted within seconds.
echo "── tenants with no sandbox at all ─────────────────"
# PER-TENANT ONLY. `/openshell$/` also matches bootstrap-infra-openshell,
# which is the GATEWAY chart -- force-syncing that rolls the StatefulSet
# every sandbox on the cluster is attached to, turning a repair into an
# outage. Tenant Applications are claws-<id>-openshell; the platform ones
# are bootstrap-infra-*.
APPS=$(oc get applications -n openshift-gitops --no-headers 2>/dev/null \
        | awk '$1 ~ /openshell$/ && $1 !~ /^bootstrap-/ {print $1}')
AC=$(echo "$APPS" | grep -c . || true)
if [ "$MODE" = repair ] && [ "${AC:-0}" -gt 0 ]; then
  for a in $APPS; do
    oc patch application "$a" -n openshift-gitops --type=merge \
      -p '{"operation":{"initiatedBy":{"username":"restart-recover"},"sync":{"syncStrategy":{"hook":{}}}}}' >/dev/null 2>&1
  done
  ok "re-triggered $AC openshell Application(s)"
else
  echo "  ${D}$AC openshell Application(s) would be re-synced${N}"
fi

echo "── broker pool ────────────────────────────────────"
POD1=$(oc get pods -n "$BK_NS" --no-headers 2>/dev/null | awk '/^session-broker-/{print $1; exit}')
if [ -z "$POD1" ]; then bad "no broker pod"; else
  if oc exec -n "$BK_NS" "$POD1" -- test -s /var/lib/route-lb/routes.csv >/dev/null 2>&1; then
    ok "routes.csv present in the broker"
  else
    warn "routes.csv missing — the pool cannot reload or reset"
    if [ "$MODE" = repair ]; then
      TMP=$(mktemp)
      if oc get cm broker-routes -n "$BK_NS" -o jsonpath='{.data.routes\.csv}' > "$TMP" 2>/dev/null && [ -s "$TMP" ]; then
        n=0
        for p in $(oc get pods -n "$BK_NS" --no-headers 2>/dev/null | awk '/^session-broker-/{print $1}'); do
          oc cp "$TMP" "${BK_NS}/${p}:/var/lib/route-lb/routes.csv" >/dev/null 2>&1 && n=$((n+1))
        done
        ok "restored routes.csv into $n replica(s) from the broker-routes ConfigMap"
        OUT=$(oc exec -n "$BK_NS" "$POD1" -- node -e \
          'fetch("http://localhost:3000/admin/reload",{method:"POST"}).then(r=>r.text()).then(console.log)' 2>/dev/null || true)
        [ -n "$OUT" ] && ok "reload: $OUT" || warn "reload returned nothing"
      else
        bad "no broker-routes ConfigMap to restore from — re-run update-broker-ocp.sh"
      fi
      rm -f "$TMP"
    fi
  fi
fi

echo
echo "${D}Then confirm with:  ./demo-flow-test-sandboxed.sh${N}"
