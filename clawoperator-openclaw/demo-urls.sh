#!/usr/bin/env bash
# demo-urls.sh — Display stage-ready URLs, QR code, and provider info
#
# Shows all the links you need for a demo: observability dashboards,
# FantaCo UIs, broker audience/status URLs, QR code, and model provider info.
#
# Multi-cluster mode:
#   If clusters.csv exists, shows URLs for all listed clusters.
#   Otherwise, uses the current oc context.
#
# Usage:
#   ./demo-urls.sh              # show URLs (auto-detect namespaces)
#   ./demo-urls.sh 1 5          # use agentic-user1 for FantaCo UIs
#   ./demo-urls.sh 3            # use agentic-user3 for FantaCo UIs

set -euo pipefail

NAMESPACE_PREFIX="${NAMESPACE_PREFIX:-agentic-user}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/../.env"

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

# ── Source .env ──────────────────────────────────────────────────────
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi
LLM_PROVIDER="${LLM_PROVIDER:-}"
# Legacy spelling. "litellm" is what RHDP MaaS runs underneath; it is not
# a name this demo should use. Still accepted so existing .env files and
# muscle memory keep working.
[[ "${LLM_PROVIDER:-}" == "litellm" ]] && LLM_PROVIDER="rhdp-maas"

# ── Argument parsing ────────────────────────────────────────────────
DISCOVER_ALL=false
FIRST_NS=""

# Extract --site flag before positional args
POSITIONAL_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --site) SITE_NAME="$2"; shift 2 ;;
    *) POSITIONAL_ARGS+=("$1"); shift ;;
  esac
done
set -- "${POSITIONAL_ARGS[@]+"${POSITIONAL_ARGS[@]}"}"

# Load site config (BROKER_DOMAIN, etc.)
source "${SCRIPT_DIR}/sites/resolve-site.sh"

if [[ $# -eq 0 ]]; then
  DISCOVER_ALL=true
elif [[ $# -le 2 ]]; then
  START=$1
  FIRST_NS="${NAMESPACE_PREFIX}${START}"
else
  echo "Usage: $0 [--site NAME] [start] [end]"
  echo "  $0          → auto-detect first namespace for FantaCo UIs"
  echo "  $0 1 5      → use ${NAMESPACE_PREFIX}1 for FantaCo UIs"
  echo "  $0 3        → use ${NAMESPACE_PREFIX}3 for FantaCo UIs"
  exit 1
fi

# ── Build cluster list ──────────────────────────────────────────────
CLUSTER_IDS=()
CLUSTER_KUBECONFIGS=()
CLUSTER_GUIDS_LIST=()

if [[ -f "$CLUSTERS_CSV" ]]; then
  while IFS=, read -r cluster_id kubeconfig_path; do
    [[ "$cluster_id" =~ ^[[:space:]]*# ]] && continue
    [[ -z "$cluster_id" ]] && continue
    cluster_id=$(echo "$cluster_id" | xargs)
    kubeconfig_path=$(echo "$kubeconfig_path" | xargs)
    if [[ ! -f "$kubeconfig_path" ]]; then
      echo -e "${RED}✗${RESET} Cluster ${cluster_id}: kubeconfig not found: ${kubeconfig_path}"
      exit 1
    fi
    if ! KUBECONFIG="$kubeconfig_path" oc whoami &>/dev/null; then
      echo -e "${RED}✗${RESET} Cluster ${cluster_id}: not logged in (KUBECONFIG=${kubeconfig_path})"
      exit 1
    fi
    GUID=$(KUBECONFIG="$kubeconfig_path" oc whoami --show-server 2>/dev/null | sed -E 's|^https?://api\.(ocp\.)?(cluster-)?([^.:]+).*|\3|')
    CLUSTER_IDS+=("$cluster_id")
    CLUSTER_KUBECONFIGS+=("$kubeconfig_path")
    CLUSTER_GUIDS_LIST+=("$GUID")
  done < "$CLUSTERS_CSV"

  if [[ ${#CLUSTER_IDS[@]} -eq 0 ]]; then
    echo -e "${RED}Error: clusters.csv has no valid entries.${RESET}"
    exit 1
  fi
else
  if ! oc whoami &>/dev/null; then
    echo "Error: Not logged in to OpenShift. Run 'oc login' first."
    exit 1
  fi
  # STRIP `rosa-` TOO, or this disagrees with install-gitops.sh about what the
  # GUID is and .state/ silently grows two directories for one cluster. Already
  # happened on rosa-4brhx: .state/4brhx/ holds seats.htpasswd (written by
  # install-gitops.sh, which derives the guid from the apps domain) and
  # .state/rosa-4brhx/ holds broker.env (written from here). Neither script
  # then finds the other's state, which is why the broker lookup below had to
  # learn to read the cluster instead.
  GUID=$(oc whoami --show-server 2>/dev/null \
          | sed -E 's|^https?://api\.(ocp\.)?(cluster-)?(rosa-)?([^.:]+).*|\4|')
  if [[ -z "$GUID" ]]; then
    echo "Error: could not extract cluster GUID from 'oc whoami --show-server'" >&2
    exit 1
  fi
  CLUSTER_IDS+=("default")
  CLUSTER_KUBECONFIGS+=("${KUBECONFIG:-$HOME/.kube/config}")
  CLUSTER_GUIDS_LIST+=("$GUID")
fi

TOTAL_CLUSTER_COUNT=${#CLUSTER_IDS[@]}
MULTI_CLUSTER=$([[ $TOTAL_CLUSTER_COUNT -gt 1 ]] && echo true || echo false)

# ── Collect broker state (use first cluster with a broker.env) ──────
BROKER_AUDIENCE_ID=""
BROKER_STATUS_KEY=""
for GUID in "${CLUSTER_GUIDS_LIST[@]}"; do
  BROKER_STATE_FILE="${SCRIPT_DIR}/.state/${GUID}/broker.env"
  if [[ -f "$BROKER_STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$BROKER_STATE_FILE"
    BROKER_AUDIENCE_ID="${AUDIENCE_CODE:-}"
    BROKER_STATUS_KEY="${STATUS_KEY:-}"
    break
  fi
done

# THE LOCAL FILE ONLY EXISTS ON A SCRIPTS INSTALL, and there is no longer any
# reason to assume one. .state/<guid>/broker.env is written by
# update-broker-ocp.sh; on a GitOps install the broker-refresh hook registers
# the pool from inside the cluster and nothing is ever written here. The
# effect was not a missing line but a missing QR CODE -- demo-urls.sh printed
# "not found (run audience-reset.sh first)" and skipped the code entirely, on
# a cluster whose broker was serving 150 seats perfectly. Measured on
# rosa-jm92h 2026-12-15.
#
# So fall back to the cluster, which is authoritative either way. The audience
# code is read off a seat Route rather than recomputed from the guid: the
# broker derives it from the route hostnames (claw-<code>-user<N>), so the
# hostname IS the answer and a second derivation is one more thing that can
# disagree.
if [[ -z "$BROKER_AUDIENCE_ID" ]]; then
  BROKER_AUDIENCE_ID=$(oc get route -A \
    -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null \
    | grep -m1 '^claw-[a-z0-9]*-user' \
    | sed -n 's/^claw-\([a-z0-9]*\)-user.*/\1/p' || true)
fi
if [[ -z "$BROKER_STATUS_KEY" ]]; then
  BROKER_STATUS_KEY=$(oc get secret session-broker-status -n session-broker \
    -o jsonpath='{.data.status-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
fi

# ══════════════════════════════════════════════════════════════════════
# Per-cluster URLs
# ══════════════════════════════════════════════════════════════════════

for ci in "${!CLUSTER_IDS[@]}"; do
  CID="${CLUSTER_IDS[$ci]}"
  CKUBE="${CLUSTER_KUBECONFIGS[$ci]}"
  export KUBECONFIG="$CKUBE"

  APPS_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)
  [[ -z "$APPS_DOMAIN" ]] && continue

  # Determine which namespace to use for FantaCo UIs
  NS_FOR_UI="$FIRST_NS"
  if [[ -z "$NS_FOR_UI" ]]; then
    NS_FOR_UI=$(oc get ns --no-headers 2>/dev/null | awk '{print $1}' | grep "^${NAMESPACE_PREFIX}" | sort -V | head -1 || true)
  fi

  echo ""
  echo -e "${BOLD}════════════════════════════════════════════${RESET}"
  if $MULTI_CLUSTER; then
    echo -e "${BOLD}  Stage-Ready URLs — ${CID}${RESET}"
  else
    echo -e "${BOLD}  Stage-Ready URLs${RESET}"
  fi
  echo -e "${BOLD}════════════════════════════════════════════${RESET}"

  # OpenShift Console
  echo ""
  echo -e "  ${BOLD}OpenShift Console:${RESET}"
  echo -e "    Observe > Logs:   ${DIM}https://console-openshift-console.${APPS_DOMAIN}/monitoring/logs${RESET}"

  # Observability
  echo ""
  echo -e "  ${BOLD}Observability:${RESET}"

  GRAFANA_HOST=$(oc get route grafana-route -n grafana -o jsonpath='{.spec.host}' 2>/dev/null || true)
  if [[ -n "$GRAFANA_HOST" ]]; then
    echo -e "    Grafana:          ${DIM}https://${GRAFANA_HOST}${RESET}"
  else
    echo -e "    Grafana:          ${YELLOW}route not found${RESET}"
  fi

  MLFLOW_HOST=$(oc get route mlflow -n mlflow -o jsonpath='{.spec.host}' 2>/dev/null || true)
  if [[ -n "$MLFLOW_HOST" ]]; then
    echo -e "    MLflow Traces:    ${DIM}https://${MLFLOW_HOST}/#/experiments/1/traces${RESET}"
  else
    echo -e "    MLflow Traces:    ${YELLOW}route not found${RESET}"
  fi

  LANGFUSE_HOST=$(oc get route langfuse -n langfuse -o jsonpath='{.spec.host}' 2>/dev/null || true)
  if [[ -n "$LANGFUSE_HOST" ]]; then
    echo -e "    Langfuse Traces:  ${DIM}https://${LANGFUSE_HOST}/project/openclaw-traces/traces${RESET}"
  else
    echo -e "    Langfuse Traces:  ${YELLOW}route not found${RESET}"
  fi

  # FantaCo UIs
  if [[ -n "$NS_FOR_UI" ]]; then
    echo ""
    echo -e "  ${BOLD}FantaCo UIs (${NS_FOR_UI}):${RESET}"

    CUSTOMER_HOST=$(oc get route fantaco-customer-service -n "$NS_FOR_UI" -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ -n "$CUSTOMER_HOST" ]]; then
      echo -e "    Customers:        ${DIM}https://${CUSTOMER_HOST}/customers/index.html${RESET}"
    else
      echo -e "    Customers:        ${YELLOW}route not found${RESET}"
    fi

    PRODUCT_HOST=$(oc get route fantaco-product-service -n "$NS_FOR_UI" -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ -n "$PRODUCT_HOST" ]]; then
      echo -e "    Products:         ${DIM}https://${PRODUCT_HOST}/catalog/index.html${RESET}"
    else
      echo -e "    Products:         ${YELLOW}route not found${RESET}"
    fi

    ORDERS_HOST=$(oc get route fantaco-sales-order-service -n "$NS_FOR_UI" -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ -n "$ORDERS_HOST" ]]; then
      echo -e "    Orders:           ${DIM}https://${ORDERS_HOST}/orders/index.html${RESET}"
    else
      echo -e "    Orders:           ${YELLOW}route not found${RESET}"
    fi
  fi

  echo ""
  echo -e "${BOLD}════════════════════════════════════════════${RESET}"
done

# ── Session Broker (once, not per-cluster) ──────────────────────────
echo ""
echo -e "${BOLD}════════════════════════════════════════════${RESET}"
echo -e "${BOLD}  Session Broker${RESET}"
echo -e "${BOLD}════════════════════════════════════════════${RESET}"

# The loop above leaves the ambient context on the last cluster, which may not
# host the shared broker. Find its Route in the configured cluster list.
OCP_BROKER_HOST=""
for CKUBE in "${CLUSTER_KUBECONFIGS[@]}"; do
  OCP_BROKER_HOST=$(KUBECONFIG="$CKUBE" oc get route session-broker -n session-broker \
    -o jsonpath='{.spec.host}' 2>/dev/null || true)
  [[ -n "$OCP_BROKER_HOST" ]] && break
done
if [[ -n "$OCP_BROKER_HOST" ]]; then
  BROKER_URL_BASE="$OCP_BROKER_HOST"
  echo -e "    Mode:             ${DIM}OpenShift (no custom domain)${RESET}"
else
  BROKER_URL_BASE="$BROKER_DOMAIN"
fi

if [[ -n "$BROKER_AUDIENCE_ID" ]]; then
  echo -e "    Audience URL:     ${DIM}https://${BROKER_URL_BASE}/${BROKER_AUDIENCE_ID}${RESET}"
else
  echo -e "    Audience URL:     ${YELLOW}not found (run audience-reset.sh first)${RESET}"
fi

if [[ -n "$BROKER_STATUS_KEY" ]]; then
  echo -e "    Status board:     ${DIM}https://${BROKER_URL_BASE}/status?key=${BROKER_STATUS_KEY}${RESET}"
else
  echo -e "    Status board:     ${YELLOW}STATUS_KEY not found${RESET}"
fi

# QR Code
echo ""
echo -e "  ${BOLD}QR Code:${RESET}"

if [[ -n "$BROKER_AUDIENCE_ID" ]]; then
  QR_URL="https://${BROKER_URL_BASE}/${BROKER_AUDIENCE_ID}"
  QR_PNG="${SCRIPT_DIR}/qr-code.png"
  QR_ID_FILE="${SCRIPT_DIR}/qr-code.id"

  NEEDS_REGEN=false
  if [[ ! -f "$QR_PNG" ]]; then
    NEEDS_REGEN=true
  elif [[ ! -f "$QR_ID_FILE" ]] || [[ "$(cat "$QR_ID_FILE" 2>/dev/null)" != "$BROKER_AUDIENCE_ID" ]]; then
    NEEDS_REGEN=true
  fi

  if $NEEDS_REGEN; then
    if command -v qrencode &>/dev/null; then
      echo ""
      qrencode -t ANSIUTF8 "$QR_URL" 2>/dev/null || true
      echo ""
      qrencode -o "$QR_PNG" -s 10 "$QR_URL" 2>/dev/null && \
        echo "$BROKER_AUDIENCE_ID" > "$QR_ID_FILE" && \
        echo -e "    QR code generated: ${DIM}${QR_PNG}${RESET}" || true
    else
      echo -e "    ${YELLOW}qrencode not installed (brew install qrencode)${RESET}"
    fi
  else
    echo -e "    QR code up-to-date: ${DIM}${QR_PNG}${RESET}"
    echo ""
    qrencode -t ANSIUTF8 "$QR_URL" 2>/dev/null || true
    echo ""
  fi
else
  echo -e "    ${YELLOW}Skipped — audience-id not yet configured${RESET}"
fi

# Model Provider / OpenRouter balance
echo ""
echo -e "  ${BOLD}Model Provider:${RESET}"

if [[ "$LLM_PROVIDER" == "openrouter" ]]; then
  echo -e "    Provider:         ${DIM}openrouter (${OPENROUTER_MODEL:-unknown})${RESET}"
  if [[ -n "${OPENROUTER_API_KEY:-}" ]]; then
    OR_RESP=$(curl -sf --connect-timeout 5 "https://openrouter.ai/api/v1/auth/key" \
      -H "Authorization: Bearer ${OPENROUTER_API_KEY}" 2>/dev/null || true)
    if [[ -n "$OR_RESP" ]]; then
      OR_USAGE=$(echo "$OR_RESP" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print(f\"{d['data']['usage']:.2f}\")
except: print('unknown')
" 2>/dev/null || echo "unknown")
      echo -e "    OpenRouter spend: ${DIM}\$${OR_USAGE}${RESET}"
    else
      echo -e "    OpenRouter spend: ${YELLOW}API unreachable${RESET}"
    fi
  else
    echo -e "    OpenRouter spend: ${YELLOW}OPENROUTER_API_KEY not set${RESET}"
  fi
elif [[ "$LLM_PROVIDER" == "gcp" ]]; then
  echo -e "    Provider:         ${DIM}gcp (${GEMINI_MODEL:-unknown})${RESET}"
elif [[ "$LLM_PROVIDER" == "rhdp-maas" ]]; then
  # MAAS_MODEL FIRST, and the two disagree in practice. LLM_MODEL_NAME is the
  # seat-side model name and goes stale: on rosa-jm92h .env still carried
  # qwen3-235b-a22b from a previous cluster while MAAS_MODEL -- the value
  # actually handed to the chart, and the only model the RHDP key will serve
  # -- was amazon-ergo-a55b. This line is read off a stage, so printing the
  # wrong model is worse than printing none.
  echo -e "    Provider:         ${DIM}rhdp-maas (${MAAS_MODEL:-${LLM_MODEL_NAME:-unknown}})${RESET}"
else
  echo -e "    Provider:         ${DIM}${LLM_PROVIDER:-not set}${RESET}"
fi

echo ""
echo -e "${BOLD}════════════════════════════════════════════${RESET}"
echo ""

# ── Write the per-cluster link sheet ─────────────────────────────────────────
# GENERATED, NOT HAND-WRITTEN, and not in git. A cluster-specific document in
# the repo is stale by construction -- gitops/DEMO-LINKS.md spent weeks
# describing a cluster that no longer existed, with the wrong seat count and
# the wrong model, while being the first thing anyone opened. So it is written
# here, from the live cluster, into .state/<guid>/ beside seats.htpasswd and
# broker.env, and regenerated by re-running this script.
#
# BOTH broker links are resolved, not left as <key> placeholders. The presenter
# URL is useless without the status key pasted in, and a reader who has to go
# and fetch it will paste the wrong thing under time pressure.
SHEET_DIR="${SCRIPT_DIR}/.state/${CLUSTER_GUIDS_LIST[0]}"
SHEET="${SHEET_DIR}/DEMO-LINKS.md"
mkdir -p "$SHEET_DIR" && chmod 700 "$SHEET_DIR" 2>/dev/null || true
SEATS_SEEN=$(oc get ns --no-headers 2>/dev/null | grep -c "^${NAMESPACE_PREFIX}" || echo "?")
MODEL_NOW="${MAAS_MODEL:-${LLM_MODEL_NAME:-unknown}}"
{
  echo "# Demo links — ${CLUSTER_GUIDS_LIST[0]}"
  echo
  echo "Generated by demo-urls.sh on $(date -u '+%Y-%m-%d %H:%M UTC') from the live"
  echo "cluster. Re-run the script to refresh. Not in git: this file is per-cluster."
  echo
  echo "- apps domain: \`${APPS_DOMAIN:-unknown}\`"
  echo "- seats: ${SEATS_SEEN}   model: \`${MODEL_NOW}\`"
  echo
  echo "## Broker"
  echo
  if [[ -n "${BROKER_URL_BASE:-}" && -n "${BROKER_AUDIENCE_ID:-}" ]]; then
    echo "**Attendee** — put this on the slide / QR code. Each visit assigns a seat,"
    echo "so do not click it while testing; use a \`claw-…-user<N>\` URL instead."
    echo
    echo "    https://${BROKER_URL_BASE}/${BROKER_AUDIENCE_ID}"
    echo
  else
    echo "_Attendee URL unavailable: no audience code found._"
    echo
  fi
  if [[ -n "${BROKER_URL_BASE:-}" && -n "${BROKER_STATUS_KEY:-}" ]]; then
    echo "**Presenter** — live status board, refreshes every 5s."
    echo
    echo "    https://${BROKER_URL_BASE}/status?key=${BROKER_STATUS_KEY}"
    echo
    echo "JSON for scripting:"
    echo
    echo "    https://${BROKER_URL_BASE}/status/api?key=${BROKER_STATUS_KEY}"
    echo
  else
    echo "_Presenter URL unavailable: no status key found._"
    echo
  fi
  if [[ -n "${BROKER_AUDIENCE_ID:-}" ]]; then
    echo "**Individual seats**"
    echo
    echo "    https://claw-${BROKER_AUDIENCE_ID}-user<N>.${APPS_DOMAIN}   N = 1..${SEATS_SEEN}"
    echo
  fi
  echo "## Platform"
  echo
  # NO `sed 1i` HERE. BSD sed (macOS, which is where this is run from) rejects
  # `1i text` -- it wants `1i\` and a newline -- so the whole pipeline failed
  # and, because this block redirects stderr, the Platform table silently came
  # out EMPTY while the script reported success. Print the header directly.
  echo "| namespace | route | url |"
  echo "|---|---|---|"
  oc get route -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.spec.host}{"\n"}{end}' 2>/dev/null \
    | grep -vE "^${NAMESPACE_PREFIX}[0-9]" \
    | sort | awk -F'\t' 'NF==3 && $3 != "" {printf "| %s | %s | https://%s |\n", $1, $2, $3}'
  echo
  echo "## Verify"
  echo
  echo "    SEATS=${SEATS_SEEN} ./install-gitops.sh --verify"
  echo
  echo "Argo green is not evidence — check the objects."
} > "$SHEET" 2>/dev/null && chmod 600 "$SHEET" && \
  echo -e "  ${GREEN}✓${RESET} link sheet written: ${DIM}${SHEET/#$HOME/\~}${RESET}" || \
  echo -e "  ${YELLOW}!${RESET} could not write ${SHEET}"
echo ""
