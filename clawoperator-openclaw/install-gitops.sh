#!/usr/bin/env bash
# install-gitops.sh — the whole demo, from one Application.
#
# This replaces Section A of QUICKSTART.md: instead of running forty scripts in
# the right order, install OpenShift GitOps and apply one root Application. The
# chart under gitops/ is then responsible for everything, and `oc get
# applications` is the state of the install.
#
# WHAT THIS SCRIPT IS FOR, given the chart does the work. Four things that Argo
# genuinely cannot do for itself:
#
#  1. BOOTSTRAP. Argo cannot install Argo. The operator, its Subscription, and
#     cluster-admin for its controller have to exist first — the chart creates
#     operators, CRDs and namespaces, which a namespace-scoped controller
#     cannot.
#  2. DISCOVERY. Argo renders Helm CLIENT-SIDE, so `lookup` always returns
#     empty and the chart cannot read anything off the cluster it is about to
#     configure. Four values therefore have to be handed in, and getting any of
#     them wrong fails far from the cause — see discover() below.
#  3. THE ONE CREDENTIAL. The upstream MaaS key cannot live in git.
#  4. HOSTED CONTROL PLANES. On ROSA HCP `oauth/cluster` cannot be modified
#     from inside the cluster at all, so seat identities need `rosa` from a
#     machine that can reach the management side.
#
# AND READINESS, WHICH IS THE PART WORTH READING. `--wait` does NOT stop at
# "every Application is green", because on rosa-4brhx 418 of 419 Applications
# were Synced+Healthy while the MaaS chain was dead, Loki was empty, the usage
# dashboard read zero and a console proxy was deadlocked. Argo reports whether
# it applied what git says; it cannot report whether the result works. So
# --wait ends by proving function: an inference call, a sandbox count, a key
# count, a collector, a scrape label.
#
# Usage:
#   ./install-gitops.sh                  # install, then wait and verify
#   ./install-gitops.sh --check          # report what it WOULD do, change nothing
#   ./install-gitops.sh --wait           # skip install, watch and verify
#   ./install-gitops.sh --verify         # run the functional checks once and exit
#   ./install-gitops.sh --seats 100      # seat count (default: $SEATS, else 1)
#
# Nothing here is destructive: every step is create-if-absent or a merge patch,
# and re-running it is how you pick up a changed value.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ARGO_NS=openshift-gitops
APP_NAME=openclaw-on-openshift
CHART_PATH=clawoperator-openclaw/gitops
MODE=install
SEATS="${SEATS:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)   MODE=check ;;
    --wait)    MODE=wait ;;
    --verify)  MODE=verify ;;
    --seat-identities) MODE=identities ;;
    --seats)   SEATS="${2:-}"; shift ;;
    -h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown flag: $1" >&2; exit 1 ;;
  esac
  shift
done

for c in oc python3; do
  command -v "$c" >/dev/null || { echo "Missing $c" >&2; exit 1; }
done
oc whoami >/dev/null || { echo "Not logged in. Run cluster-login.sh first." >&2; exit 1; }

GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YEL=$'\033[0;33m'; DIM=$'\033[2m'; RST=$'\033[0m'
ok()   { echo "  ${GREEN}✓${RST} $*"; }
bad()  { echo "  ${RED}✗${RST} $*"; }
warn() { echo "  ${YEL}!${RST} $*"; }
note() { echo "  ${DIM}$*${RST}"; }
hdr()  { echo; echo "── $* ──────────────────────────────────────────" ; }

FAILED=0
fail() { bad "$*"; FAILED=$((FAILED + 1)); }

# ── The one credential ───────────────────────────────────────────────────────
# Same .env every other script in this directory reads. Deliberately refused
# rather than defaulted: with no key the chart does not render the MaaS
# Application AT ALL, which is correct behaviour and completely silent — you
# get a cluster that installs cleanly and fails on the first inference.
[[ -f "$SCRIPT_DIR/../.env" ]] && . "$SCRIPT_DIR/../.env"
MAAS_KEY="${MAAS_UPSTREAM_API_KEY:-}"

# THE MODEL TRAVELS WITH THE KEY, and on a standalone install nothing else
# supplies it. An RHDP order injects litemaas.model; here the chart falls back
# to its own `maas.model` default, which is a model the key may not serve at
# all. The RHDP key issued for rosa-jm92h serves ONLY amazon-ergo-a55b, so a
# chart defaulting to qwen gives you a MaaS chain that reaches Ready and then
# 400s on every inference. Empty means "trust the chart default".
MAAS_MODEL="${MAAS_MODEL:-}"

# ── Discovery ────────────────────────────────────────────────────────────────
# Every value here exists because Helm cannot find it out for itself under
# Argo, and every one of them has a measured failure attached.
discover() {
  APPS_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)

  # The GUID seeds deterministic database passwords and the audience code, so
  # it must be stable across re-runs. The apps domain carries it on every
  # cluster shape this demo runs on: apps.<guid>.<base> on RHDP,
  # apps.rosa.rosa-<guid>.<base> on ROSA.
  GUID="${GUID:-}"
  if [[ -z "$GUID" ]]; then
    GUID=$(echo "$APPS_DOMAIN" | sed -n 's/^apps\.\(rosa\.\)\{0,1\}\(rosa-\)\{0,1\}\([a-z0-9]\{4,6\}\)\..*/\3/p')
  fi

  # THE ROSA TRAP, and it is expensive. The chart defaults this to
  # cert-manager-ingress-cert, which is what cert-manager creates on an RHDP
  # sandbox. ROSA names it after the internal cluster id instead, so the
  # default resolves to nothing, the MaaS Gateway sits at "invalid certificate
  # reference", and A DEGRADED RESOURCE HOLDS ITS SYNC WAVE — the whole MaaS
  # chain below it reads Missing rather than broken, and the PostSync hook that
  # annotates the Authorino Service never runs either. That last part presents
  # as an Authorino TLS deadlock, four layers from the actual cause.
  TLS_SECRET=$(oc get ingresscontroller default -n openshift-ingress-operator \
                 -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null || true)

  # LokiStack's CRD REQUIRES spec.storageClassName and rejects the object
  # without it — unlike a PVC, which may omit it and take the cluster default.
  # So an empty value here is a hard failure later, not a fallback.
  STORAGE_CLASS="${STORAGE_CLASS:-}"
  if [[ -z "$STORAGE_CLASS" ]]; then
    STORAGE_CLASS=$(oc get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1)
  fi

  # Full ODF may already be installed (AgnosticV/RHDP does it). Two installs
  # brick openshift-storage, so the chart's own MCG is opt-in and this decides.
  #
  # THE TEST IS StorageCluster, NOT THE noobaa StorageClass, and the difference
  # matters on every re-run. The chart's own standalone MCG creates a NooBaa CR
  # and an openshift-storage.noobaa.io StorageClass but NO StorageCluster — so
  # keying off the StorageClass would see the chart's own work, decide ODF was
  # already present, set this false, and the next sync would prune the NooBaa
  # that Loki's bucket is sitting on. Detect the thing only a full ODF install
  # creates.
  if [[ -n "$(oc get storagecluster -A --no-headers 2>/dev/null)" ]]; then
    ODF_MCG=false
  else
    ODF_MCG=true
  fi

  # External == a hosted control plane (ROSA HCP). oauth/cluster cannot be
  # modified from inside, so seat identities need `rosa` from the bastion.
  TOPOLOGY=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}' 2>/dev/null || true)

  SEATS="${SEATS:-1}"
}

report_discovery() {
  hdr "discovered"
  [[ -n "$APPS_DOMAIN"   ]] && ok "apps domain      $APPS_DOMAIN"        || fail "apps domain      could not read ingresses.config/cluster"
  [[ -n "$GUID"          ]] && ok "guid             $GUID"               || fail "guid             not derivable from the domain; export GUID=..."
  [[ -n "$TLS_SECRET"    ]] && ok "ingress cert     $TLS_SECRET"         || warn "ingress cert     none set; the chart default will be used and is wrong on ROSA"
  [[ -n "$STORAGE_CLASS" ]] && ok "storage class    $STORAGE_CLASS"      || fail "storage class    no default StorageClass; export STORAGE_CLASS=..."
  ok "seats            $SEATS"
  ok "chart MCG        $ODF_MCG $( [[ "$ODF_MCG" == false ]] && echo '(ODF already present)')"
  ok "control plane    ${TOPOLOGY:-unknown}"
  [[ -n "$MAAS_MODEL" ]] && ok "model            $MAAS_MODEL" \
                         || warn "model            not set in ../.env; the chart default will be used"
  if [[ -n "$MAAS_KEY" ]]; then
    ok "upstream MaaS key present (${#MAAS_KEY} chars)"
  else
    fail "upstream MaaS key MISSING — set MAAS_UPSTREAM_API_KEY in ../.env"
    note "Without it the MaaS Application is not rendered at all. The install"
    note "will look clean and the first inference will fail."
  fi
}

# ── Argo CD ──────────────────────────────────────────────────────────────────
install_argocd() {
  hdr "OpenShift GitOps"
  if oc get deployment "${ARGO_NS}-application-controller" -n "$ARGO_NS" >/dev/null 2>&1 \
     || oc get statefulset "${ARGO_NS}-application-controller" -n "$ARGO_NS" >/dev/null 2>&1; then
    ok "already installed"
  else
    oc apply -f - >/dev/null <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-gitops-operator
  namespace: openshift-operators
spec:
  channel: latest
  installPlanApproval: Automatic
  name: openshift-gitops-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
    ok "subscription created"
    local i
    for i in $(seq 1 60); do
      oc get statefulset "${ARGO_NS}-application-controller" -n "$ARGO_NS" >/dev/null 2>&1 && break
      [[ "$i" == 60 ]] && { fail "Argo CD did not appear in 10 minutes"; return 1; }
      sleep 10
    done
    ok "Argo CD up after $((i * 10))s"
  fi

  # CLUSTER-ADMIN, AND IT IS NOT OPTIONAL. The chart installs operators,
  # creates CRDs and makes namespaces; the default namespace-scoped controller
  # cannot do any of it, and the failure reads as a pile of unrelated
  # "forbidden" messages across a dozen Applications.
  local sa
  for sa in argocd-application-controller argocd-server; do
    if oc get clusterrolebinding 2>/dev/null \
         | grep -q "${ARGO_NS}-${sa}"; then
      ok "cluster-admin: $sa"
    else
      oc adm policy add-cluster-role-to-user cluster-admin \
        -z "${ARGO_NS}-${sa}" -n "$ARGO_NS" >/dev/null 2>&1 \
        && ok "cluster-admin granted: $sa" \
        || fail "could not grant cluster-admin to $sa"
    fi
  done
}

# ── The one apply ────────────────────────────────────────────────────────────
apply_root() {
  hdr "root Application"
  # Written through a temp file rather than a pipe so the key never appears in
  # `ps`, and removed immediately afterwards.
  local f; f=$(mktemp); chmod 600 "$f"
  cat > "$f" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $APP_NAME
  namespace: $ARGO_NS
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: ${GITOPS_REPO:-https://github.com/blues-man/fantaco-redhat-summit-2026.git}
    targetRevision: ${GITOPS_REVISION:-feat/gitops-openclaw-demo}
    path: $CHART_PATH
    helm:
      parameters:
        - name: seats.count
          value: "$SEATS"
        - name: deployer.guid
          value: "$GUID"
        - name: deployer.domain
          value: "$APPS_DOMAIN"
        - name: storage.className
          value: "$STORAGE_CLASS"
        - name: components.odfMcg.enabled
          value: "$ODF_MCG"
$( [[ -n "$TLS_SECRET" ]] && printf '        - name: maas.tlsSecretName\n          value: "%s"\n' "$TLS_SECRET" )
$( [[ -n "$MAAS_MODEL"  ]] && printf '        - name: maas.model\n          value: "%s"\n' "$MAAS_MODEL" )
        - name: maas.upstreamApiKey
          value: "$MAAS_KEY"
  destination:
    server: https://kubernetes.default.svc
    namespace: $ARGO_NS
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF
  oc apply -f "$f" >/dev/null && ok "applied $APP_NAME"
  rm -f "$f"
  note "everything else is a consequence of this one object"
}

# ── Seat identities ──────────────────────────────────────────────────────────
# THE PASSWORD IS NOT A CHOICE HERE, and that is the whole reason this lives in
# this script rather than in create-seat-users.sh. The chart derives it --
# sha256("<guid>-seats-v1") truncated to 12 -- and components.seatKeys logs in
# AS each seat with that exact value to mint a MaaS key attributable to them.
# create-seat-users.sh defaults to a random password per seat, which is the
# better default for its own purposes and silently wrong here: every one of the
# N mints fails with "could not log in as agentic-user<N>", the Job reports
# minted=0 failed=N, and every seat sits at CredentialsResolved=False.
seat_password() {
  printf '%s-seats-v1' "$GUID" | shasum -a 256 2>/dev/null | cut -c1-12 \
    || printf '%s-seats-v1' "$GUID" | sha256sum | cut -c1-12
}

# ON A HOSTED CONTROL PLANE THIS MUST HAPPEN BEFORE THE INSTALL, not after.
# oauth/cluster cannot be modified from inside the cluster, so the chart's own
# IdP hook writes the htpasswd data and stops -- correctly. But seat-keys runs
# at wave 17 and needs the IdP to already exist, and on a 100-seat cluster that
# is maybe forty minutes after `oc apply`. Create the identities first and the
# race cannot happen.
seat_identities() {
  local pw file
  pw=$(seat_password)
  file="$SCRIPT_DIR/.state/$GUID/seats.htpasswd"

  # ORDER MATTERS, and getting it wrong disables this on a fresh clone. The
  # .gitignore entry is `clawoperator-openclaw/.state/` WITH a trailing slash
  # -- a directory-only pattern -- and `git check-ignore` does not match a
  # path that does not exist as a directory yet. Checking before creating
  # therefore refuses on every clone that has never run this, and passes only
  # on one where some earlier run happened to leave .state behind. Create,
  # then check: the check still does its job, because a .state that is NOT
  # ignored will not start matching just because it exists.
  mkdir -p "$(dirname "$file")"
  chmod 700 "$SCRIPT_DIR/.state" "$(dirname "$file")"
  if ! git -C "$SCRIPT_DIR" check-ignore -q "$SCRIPT_DIR/.state" 2>/dev/null; then
    fail ".state is not gitignored; refusing to write credentials there"
    return 1
  fi

  # htpasswd, not a hand-rolled hash: OpenShift's provider is particular about
  # the format and bcrypt is not in the python standard library. Fail loudly
  # rather than write something the IdP will silently reject.
  if ! command -v htpasswd >/dev/null; then
    fail "htpasswd not found (httpd-tools / apache2-utils) — cannot build the file"
    return 1
  fi

  : > "$file"; chmod 600 "$file"
  local i
  for i in $(seq 1 "$SEATS"); do
    htpasswd -bB -n "agentic-user${i}" "$pw" 2>/dev/null | grep . >> "$file"
  done
  ok "htpasswd written for $SEATS seats: ${file/#$HOME/\~}"

  if [[ "$TOPOLOGY" != "External" ]]; then
    note "Not a hosted control plane — the chart's own IdP hook will apply this."
    note "Nothing more to do here."
    return 0
  fi

  # THE ROSA CLUSTER NAME IS NOT THE GUID, and defaulting it to the guid
  # prints a command that looks right and fails: on rosa-jm92h the guid is
  # jm92h but `rosa` only knows the cluster as rosa-jm92h, so the suggested
  # line below came back "There is no cluster with identifier 'jm92h'".
  # The apps domain carries the real name -- apps.rosa.<cluster>.<base> on
  # ROSA -- so read it from there and keep the guid only as a last resort.
  local cluster
  cluster="${ROSA_CLUSTER:-$(echo "$APPS_DOMAIN" | sed -n 's/^apps\.rosa\.\([a-z0-9-]*\)\..*/\1/p')}"
  cluster="${cluster:-$GUID}"
  if command -v rosa >/dev/null && rosa whoami >/dev/null 2>&1; then
    if rosa list idp --cluster="$cluster" 2>/dev/null | grep -q '^seats'; then
      ok "IdP 'seats' already exists on $cluster"
    else
      rosa create idp --cluster="$cluster" --type=htpasswd --name=seats \
        --from-file="$file" >/dev/null 2>&1 \
        && ok "IdP 'seats' created on $cluster (takes a few minutes to activate)" \
        || fail "rosa create idp failed — run it by hand, see below"
    fi
  else
    warn "no usable rosa CLI here. Run this from a machine that has one:"
    note "  scp ${file/#$HOME/\~} <bastion>:/tmp/seats.htpasswd"
    note "  rosa create idp --cluster=$cluster --type=htpasswd --name=seats \\"
    note "    --from-file=/tmp/seats.htpasswd && rm -f /tmp/seats.htpasswd"
    note ""
    note "Do it BEFORE the seats reach wave 17, or every key mint fails."
  fi
  note "seat password: $(seat_password)   (derived; the chart expects exactly this)"
}

# ── Hosted control planes ────────────────────────────────────────────────────
rosa_idp_hint() {
  [[ "$TOPOLOGY" != "External" ]] && return 0
  hdr "seat identities (hosted control plane)"
  warn "oauth/cluster cannot be modified from inside this cluster."
  note "The chart writes the htpasswd data to secret/htpass-seat-users and stops."
  note "Seat MaaS keys are minted AS each seat, so without an IdP every key"
  note "fails to mint and usage attribution collapses into one row."
  note ""
  note "From a machine with the rosa CLI, once the secret exists:"
  note "  oc get secret htpass-seat-users -n openshift-config \\"
  note "    -o jsonpath='{.data.htpasswd}' | base64 -d > /tmp/seats.htpasswd"
  note "  rosa create idp -c <cluster> --type=htpasswd --name=seats \\"
  note "    --from-file=/tmp/seats.htpasswd && rm -f /tmp/seats.htpasswd"
}

# ── Waiting ──────────────────────────────────────────────────────────────────
# broker-build is EXCLUDED on purpose and is not a bug: its PipelineRun is
# created by a hook because OpenShift GitOps excludes tekton.dev/PipelineRun
# from sync, so the Application reports OutOfSync for ever while being
# perfectly healthy. Counting it would mean this never returns.
not_green() {
  oc get applications -n "$ARGO_NS" --no-headers \
     -o custom-columns='N:.metadata.name,S:.status.sync.status,H:.status.health.status' 2>/dev/null \
    | grep -v 'broker-build' \
    | grep -cv 'Synced  *Healthy' || true
}

wait_for_argo() {
  hdr "waiting for Argo"
  local i n last=-1
  for i in $(seq 1 120); do
    n=$(not_green)
    if [[ "$n" != "$last" ]]; then
      echo "  $(date +%H:%M:%S)  $n Application(s) not yet Synced+Healthy"
      last=$n
    fi
    [[ "$n" == "0" ]] && { ok "all Applications green after ~$((i * 15))s"; return 0; }
    sleep 15
  done
  warn "still $n not green after 30 minutes — see what is stuck with:"
  note "  oc get applications -n $ARGO_NS | grep -v 'Synced  *Healthy'"
  return 1
}

# ── Verification ─────────────────────────────────────────────────────────────
# THE POINT OF THIS SCRIPT'S EXISTENCE. Argo green means "I applied what git
# says". Each check below corresponds to something that was green and broken
# on a real cluster.
verify() {
  hdr "does it actually work"
  local want="$SEATS"

  local n; n=$(not_green)
  [[ "$n" == "0" ]] && ok "Applications: all green (broker-build excluded, see note)" \
                    || fail "Applications: $n not Synced+Healthy"

  # Sandboxes. `oc get sandboxes` prints no phase column, so read the Ready
  # condition — counting rows would call a CreateContainerConfigError healthy.
  local ready
  ready=$(oc get sandboxes -n openshell -o json 2>/dev/null | python3 -I -c '
import sys, json
try: items = json.load(sys.stdin)["items"]
except Exception: print(0); raise SystemExit
print(sum(1 for i in items
          for c in i.get("status", {}).get("conditions", [])
          if c.get("type") == "Ready" and c.get("status") == "True"))' 2>/dev/null || echo 0)
  [[ "$ready" == "$want" ]] && ok "sandboxes Ready: $ready/$want" \
                            || fail "sandboxes Ready: $ready/$want"

  local proxies
  proxies=$(oc get deploy -A --no-headers 2>/dev/null | grep -c 'openshell-console-proxy.* 1/1' || true)
  [[ "$proxies" == "$want" ]] && ok "console proxies ready: $proxies/$want" \
                              || fail "console proxies ready: $proxies/$want"

  # Keys cannot be known in advance; the Job mints them. A seat without one
  # sits at CredentialsResolved=False behind a green Application.
  local keys
  keys=$(oc get secret -A --no-headers 2>/dev/null | grep -c '^agentic-user.* maas-api-key' || true)
  [[ "$keys" == "$want" ]] && ok "per-seat MaaS keys: $keys/$want" \
                           || fail "per-seat MaaS keys: $keys/$want"

  # THE ONLY CHECK THAT PROVES THE MODEL CHAIN. Everything upstream of it can
  # be Ready while the gateway answers 503 or the key was never valid.
  #
  # max_tokens 512, NOT 5, and that is about the model rather than the check.
  # A reasoning model bills its thinking to completion_tokens before any
  # content exists, so a tiny budget returns HTTP 200 with finish_reason
  # "length" and an EMPTY answer. Measured on amazon-ergo-a55b: 20 tokens
  # gave nothing, 2048 gave "OK" for 37. This check only reads the status
  # code, so it would have passed either way -- but a human reading the log
  # next to an empty answer would reasonably conclude the demo is broken.
  #
  # AND IT READS THE ANSWER, not just the status. The two ways this check
  # lied before were a model name the key does not serve, and a reasoning
  # model returning 200 with an empty string. Both are invisible to %{http_code}.
  local key code body answer model
  model="${MAAS_MODEL:-qwen3-235b-a22b}"
  key=$(oc get secret maas-api-key -n agentic-user1 -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
  if [[ -n "$key" && -n "$APPS_DOMAIN" ]]; then
    body=$(mktemp)
    code=$(curl -s -o "$body" -w '%{http_code}' --max-time 90 \
      -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly: OK\"}],\"max_tokens\":512}" \
      "https://maas.${APPS_DOMAIN}/v1/chat/completions" 2>/dev/null || echo 000)
    answer=$(python3 -I -c '
import sys, json
try: print(json.load(open(sys.argv[1]))["choices"][0]["message"]["content"].strip())
except Exception: print("")' "$body" 2>/dev/null || true)
    rm -f "$body"
    if [[ "$code" != "200" ]]; then
      fail "inference through the MaaS gateway: $code (model $model)"
    elif [[ -z "$answer" ]]; then
      fail "inference returned 200 but an EMPTY answer (model $model) — raise max_tokens or check the model name"
    else
      ok "inference through the MaaS gateway: 200, $model said \"$answer\""
    fi
  else
    fail "inference: no key in agentic-user1 to test with"
  fi

  # Logs. A LokiStack can be Ready, bucket Bound, every pod Running, and
  # nothing writing to it — that is the shape both GitOps trees shipped for
  # months. The collector is the half that proves it.
  local d r
  d=$(oc get ds -n openshift-logging -l app.kubernetes.io/component=collector -o jsonpath='{.items[0].status.desiredNumberScheduled}' 2>/dev/null || echo 0)
  r=$(oc get ds -n openshift-logging -l app.kubernetes.io/component=collector -o jsonpath='{.items[0].status.numberReady}' 2>/dev/null || echo 0)
  if [[ "${d:-0}" -gt 0 && "${d:-0}" == "${r:-0}" ]]; then ok "log collector: ${r}/${d} nodes"
  else fail "log collector: ${r:-0}/${d:-0} nodes — Loki will be Ready and empty"; fi

  # Limitador is the sole source of authorized_hits_total and
  # authorized_calls_total, so one unscraped target reads as "nobody used the
  # demo". Checks OUR monitor, not Kuadrant's: Kuadrant recreates its own and
  # takes any label we add with it.
  local lab
  lab=$(oc get podmonitor openclaw-limitador-usage -n kuadrant-system \
          -o jsonpath='{.metadata.labels.monitoring\.opendatahub\.io/scrape}' 2>/dev/null || true)
  [[ "$lab" == "true" ]] && ok "Limitador usage monitor present and labelled" \
                         || fail "no labelled Limitador monitor — the Usage dashboard will read 0 for everything"

  # The broker is deployed by one component and FILLED by another, and a
  # healthy empty broker is indistinguishable from a working one until an
  # attendee scans the QR code. Counted from the durable ConfigMap rather
  # than the pool API, which needs the presenter key.
  local rows
  rows=$(oc get cm broker-routes -n session-broker \
           -o jsonpath='{.data.routes\.csv}' 2>/dev/null | grep -c . || true)
  [[ "${rows:-0}" == "$want" ]] && ok "broker pool: $rows/$want seats registered" \
                                || fail "broker pool: ${rows:-0}/$want — attendees will get nothing"

  # Silent at install time, fatal later: the operator OOMKills on a fleet and
  # nothing goes red, because the data plane does not need it. What stops is
  # reconciliation of every future policy change.
  local rs
  rs=$(oc get pods -n openshift-operators --no-headers 2>/dev/null \
        | awk '/kuadrant-operator-controller/{print $4}' | head -1)
  if [[ -z "$rs" ]]; then warn "RHCL operator: not found"
  elif [[ "${rs:-0}" -gt 3 ]]; then fail "RHCL operator has restarted $rs times — check for OOMKilled"
  else ok "RHCL operator stable (${rs:-0} restarts)"; fi

  hdr "result"
  if [[ "$FAILED" == 0 ]]; then
    ok "the cluster works"
    echo
    # Derived from a live Route rather than re-computed: the audience code is
    # a hash of the guid, and a second implementation of that derivation is
    # one more thing that can disagree with the chart. The seat hostnames are
    # claw-<code>-user<N>, so any one of them carries the answer.
    # BOTH LINKS, FROM THE CLUSTER, because on a GitOps install this script is
    # the only thing a presenter has to run. demo-urls.sh is the scripts-path
    # tool: it reads the audience code and status key out of
    # .state/<guid>/broker.env, a file update-broker-ocp.sh writes and that a
    # GitOps install never creates -- the broker-refresh hook registers the
    # pool from inside the cluster instead. Sending someone to that script for
    # the links they need on stage is how you end up with no QR code five
    # minutes before a demo.
    local host code broker statuskey
    host=$(oc get route -A -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null \
            | grep -m1 '^claw-[a-z0-9]*-user' || true)
    code=$(echo "$host" | sed -n 's/^claw-\([a-z0-9]*\)-user.*/\1/p')
    broker=$(oc get route session-broker -n session-broker -o jsonpath='{.spec.host}' 2>/dev/null || true)
    statuskey=$(oc get secret session-broker-status -n session-broker \
                  -o jsonpath='{.data.status-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
    if [[ -n "$broker" && -n "$code" ]]; then
      note "attendee URL:   https://${broker}/${code}"
      note "                (each visit assigns a seat -- to test, use"
      note "                 https://claw-${code}-user1.${APPS_DOMAIN} instead)"
    else
      note "attendee URL:   broker route or audience code not found"
    fi
    if [[ -n "$broker" && -n "$statuskey" ]]; then
      note "presenter URL:  https://${broker}/status?key=${statuskey}"
    else
      note "presenter URL:  secret/session-broker-status not readable"
    fi
    return 0
  fi
  bad "$FAILED check(s) failed — the install is NOT done"
  note "Argo being green does not contradict this; see the header of this script."
  return 1
}

# ── Main ─────────────────────────────────────────────────────────────────────
discover
report_discovery

case "$MODE" in
  check)
    hdr "check mode"
    note "nothing was changed. Install would apply $APP_NAME from"
    note "  ${GITOPS_REPO:-https://github.com/blues-man/fantaco-redhat-summit-2026.git}"
    note "  ${GITOPS_REVISION:-feat/gitops-openclaw-demo} / $CHART_PATH"
    exit $(( FAILED > 0 ))
    ;;
  verify) verify; exit $? ;;
  identities) seat_identities; exit $(( FAILED > 0 )) ;;
  wait)   wait_for_argo || true; verify; exit $? ;;
esac

[[ -z "$MAAS_KEY" ]] && { echo; bad "refusing to install without MAAS_UPSTREAM_API_KEY"; exit 1; }
[[ "$FAILED" -gt 0 ]] && { echo; bad "discovery failed — fix the above and re-run"; exit 1; }

install_argocd

# BEFORE the root Application, not after: see seat_identities().
hdr "seat identities"
seat_identities || warn "continuing — but seat key minting will fail without an IdP"

apply_root
rosa_idp_hint

hdr "what happens now"
note "Argo installs the platform, then the seats. Expect 30-60 minutes for the"
note "platform and a few more minutes per 10 seats. Watch it with:"
note "  oc get applications -n $ARGO_NS -w"
note "  $0 --wait        # blocks until green, then proves it works"
echo
wait_for_argo || true
verify
