#!/usr/bin/env bash
#
# Supply chain demo on the Minimum Viable Dataspace (MVD).
#
# What it does, in order:
#   1. Sends the forms in ./forms to the two companies (safe to repeat).
#   2. Runs five tests as the two companies would.
#   3. Writes the outcome to ./test-results.md.
#
# It needs the MVD to be running (see the README in this folder) and the tools
# curl, jq and kubectl, which the codespace already has.
#
# Note: test 4 removes one item, the consent offer for the consolidated asset,
# so that "before consent" can be tested every time. Nothing else is deleted.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
FORMS="$HERE/forms"
RESULTS="$HERE/test-results.md"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- The two companies ---------------------------------------------------------
# tier1 is the MVD's "provider", oem is the MVD's "consumer".
TIER1_DOOR=http://cp.provider.localhost            # management door, used by tier1's own staff
OEM_DOOR=http://cp.consumer.localhost
TIER1_PARTNER_DOOR=http://controlplane.provider.svc.cluster.local:8082/api/dsp/2025-1   # door for other companies
OEM_PARTNER_DOOR=http://controlplane.consumer.svc.cluster.local:8082/api/dsp/2025-1
TIER1_ID='did:web:identityhub.provider.svc.cluster.local%3A7083:provider'
OEM_ID='did:web:identityhub.consumer.svc.cluster.local%3A7083:consumer'
TIER2_ID='did:web:identityhub.tier2.svc.cluster.local%3A7083:tier2'   # placeholder, no such company runs yet
OEM_DOWNLOAD=http://dp.consumer.localhost/api/proxy/flows
TIER1_DOWNLOAD=http://dl.provider.localhost/api/proxy/flows
SIGN_IN=http://keycloak.localhost/realms/mvd/protocol/openid-connect/token
CONTEXT='["https://w3id.org/edc/connector/management/v2"]'
PROTOCOL='dataspace-protocol-http:2025-1'

# The MVD's demo sign-in values are read from its own files rather than repeated here.
API_KEY="$(awk '/key: X-Api-Key/{getline; print $2}' "$ROOT/Requests/collection.bru")"
ADMIN_SECRET="$(grep -A1 'name: ADMIN_CLIENT_SECRET' "$ROOT/k8s/provider/application/controlplane-seed.yaml" \
  | sed -n 's/.*value: "\(.*\)"/\1/p' | head -n1)"

for tool in curl jq kubectl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing tool: $tool"; exit 1; }
done
if [ -z "$API_KEY" ] || [ -z "$ADMIN_SECRET" ]; then
  echo "Could not read the demo sign-in values from the MVD files."; exit 1
fi

TOKEN="$(curl -s -m 20 -X POST "$SIGN_IN" -d grant_type=client_credentials -d client_id=admin \
  -d "client_secret=$ADMIN_SECRET" -d scope=management-api:admin | jq -r '.access_token // empty')"
if [ -z "$TOKEN" ]; then
  echo "Could not sign in as admin. Is the MVD running? Try: kubectl get pods -A"; exit 1
fi

# --- Small helpers -------------------------------------------------------------

SETUP_LINES=()
SETUP_OK=1

# send_form <company> <door> <path> <file>
send_form() {
  local code
  code="$(curl -s -m 30 -o "$WORK/reply" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d @"$4" "$2$3")"
  local what="${4#"$FORMS"/}"
  case "$code" in
    2*)  SETUP_LINES+=("| $1 | \`$what\` | created |") ;;
    409) SETUP_LINES+=("| $1 | \`$what\` | already there |") ;;
    *)   SETUP_LINES+=("| $1 | \`$what\` | FAILED (http $code) |"); SETUP_OK=0 ;;
  esac
}

# ask <door> <method> <path> [json]
ask() {
  if [ $# -ge 4 ]; then
    curl -s -m 30 -X "$2" -H "X-Api-Key: $API_KEY" -H 'Content-Type: application/json' -d "$4" "$1$3"
  else
    curl -s -m 30 -X "$2" -H "X-Api-Key: $API_KEY" "$1$3"
  fi
}

# The list of assets in a catalog reply (the reply names it "dataset" or "dcat:dataset").
DATASETS='[.dataset // ."dcat:dataset" // empty] | flatten'

# catalog <asker's door> <owner's partner door> <owner's id>; prints the asset names
catalog() {
  ask "$1" POST /api/mgmt/v4/catalog/request "$(jq -n --argjson ctx "$CONTEXT" --arg a "$2" --arg i "$3" --arg p "$PROTOCOL" \
    '{"@context":$ctx,"@type":"CatalogRequest",counterPartyAddress:$a,counterPartyId:$i,protocol:$p,querySpec:{offset:0,limit:50}}')" \
    > "$WORK/catalog.json"
  jq -r "$DATASETS"' | map(."@id") | join(", ")' "$WORK/catalog.json" 2>/dev/null
}
listed()   { jq -e --arg a "$1" "$DATASETS"' | any(."@id"==$a)' "$WORK/catalog.json" >/dev/null 2>&1; }
offer_id() {
  jq -r --arg a "$1" "$DATASETS"' | map(select(."@id"==$a)) | .[0] // {}
    | [.hasPolicy // ."odrl:hasPolicy" // empty] | flatten | .[0]."@id" // empty' "$WORK/catalog.json" 2>/dev/null
}

# An offer id made up by hand, for assets the asker cannot see in the catalog.
guessed_offer_id() {
  printf '%s:%s:%s' "$(printf %s "$1" | base64 -w0)" "$(printf %s "$2" | base64 -w0)" \
    "$(tr -d '\n' < /proc/sys/kernel/random/uuid | base64 -w0)"
}

# The rule every offer here carries: a dataspace member AND the named partner.
rule() {
  jq -c -n --arg p "$1" '{and:[{leftOperand:"MembershipCredential",operator:"eq",rightOperand:"active"},
                               {leftOperand:"PartnerId",operator:"eq",rightOperand:$p}]}'
}

# request_contract <asker's door> <owner's partner door> <owner's id> <asset> <offer id> <partner named in the rule>
request_contract() {
  ask "$1" POST /api/mgmt/v4/contractnegotiations "$(jq -n --argjson ctx "$CONTEXT" --arg a "$2" --arg i "$3" \
    --arg t "$4" --arg o "$5" --arg p "$PROTOCOL" --argjson c "$(rule "$6")" \
    '{"@context":$ctx,"@type":"ContractRequest",counterPartyAddress:$a,counterPartyId:$i,protocol:$p,
      policy:{"@type":"Offer","@id":$o,assigner:$i,permission:[{action:"use",constraint:$c}],prohibition:[],obligation:[],target:$t},
      callbackAddresses:[]}')" | jq -r '."@id" // empty'
}

# wait_contract <asker's door> <negotiation id>; sets C_STATE, C_AGREEMENT, C_REASON
wait_contract() {
  C_STATE="NO-REPLY"; C_AGREEMENT=""; C_REASON=""
  [ -n "$2" ] || return
  local i reply
  for i in $(seq 1 20); do
    reply="$(ask "$1" GET "/api/mgmt/v4/contractnegotiations/$2")"
    C_STATE="$(printf %s "$reply" | jq -r '.state // "UNKNOWN"')"
    case "$C_STATE" in FINALIZED|TERMINATED) break ;; esac
    sleep 2
  done
  C_AGREEMENT="$(printf %s "$reply" | jq -r '.contractAgreementId // empty')"
  C_REASON="$(printf %s "$reply" | jq -r '.errorDetail // empty' | sed -E 's/.*"reason":\["([^"]*)".*/\1/' | cut -c1-160)"
}

# start_transfer <asker's door> <owner's partner door> <owner's id> <asset> <agreement>; prints the transfer id
start_transfer() {
  ask "$1" POST /api/mgmt/v4/transferprocesses "$(jq -n --argjson ctx "$CONTEXT" --arg a "$2" --arg i "$3" \
    --arg t "$4" --arg g "$5" --arg p "$PROTOCOL" \
    '{"@context":$ctx,"@type":"TransferRequest",assetId:$t,counterPartyAddress:$a,connectorId:$i,contractId:$g,
      dataDestination:{"@type":"DataAddress",type:"HttpProxy"},protocol:$p,transferType:"HttpData-PULL"}')" | jq -r '."@id" // empty'
}

# wait_transfer <asker's door> <transfer id>; sets T_STATE
wait_transfer() {
  T_STATE="NO-REPLY"
  [ -n "$2" ] || return
  local i
  for i in $(seq 1 20); do
    T_STATE="$(ask "$1" GET "/api/mgmt/v4/transferprocesses/$2" | jq -r '.state // "UNKNOWN"')"
    case "$T_STATE" in STARTED|TERMINATED) break ;; esac
    sleep 2
  done
}

# download <address>; sets D_CODE and D_BYTES (retries briefly, a new route can take a moment)
download() {
  local i reply
  for i in $(seq 1 10); do
    reply="$(curl -s -m 30 -o "$WORK/data" -w '%{http_code} %{size_download}' "$1")"
    D_CODE="${reply%% *}"; D_BYTES="${reply##* }"
    [ "$D_CODE" = "200" ] && break
    sleep 2
  done
}

RESULT_LINES=()
DETAIL_LINES=()
PASSED=0
TOTAL=0
# record <number> <title> <expected> <actual> <pass|fail>
record() {
  TOTAL=$((TOTAL + 1))
  local mark="FAIL"
  if [ "$5" = "pass" ]; then mark="PASS"; PASSED=$((PASSED + 1)); fi
  RESULT_LINES+=("| $1 | $2 | $3 | $4 | $mark |")
  echo "Test $1: $mark - $2"
}

# --- 1. Set up -----------------------------------------------------------------

echo "Setting up the two companies..."
send_form tier1 "$TIER1_DOOR" /api/mgmt/v5/celexpressions      "$FORMS/rule-expression-partner.json"
send_form oem   "$OEM_DOOR"   /api/mgmt/v5/celexpressions      "$FORMS/rule-expression-partner.json"
for f in "$FORMS"/tier1/asset-*.json; do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/assets "$f"; done
for f in "$FORMS"/tier1/rule-*.json;  do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/policydefinitions "$f"; done
for f in "$FORMS"/tier1/offer-*.json; do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/contractdefinitions "$f"; done
for f in "$FORMS"/oem/asset-*.json;   do send_form oem "$OEM_DOOR" /api/mgmt/v4/assets "$f"; done
for f in "$FORMS"/oem/rule-*.json;    do send_form oem "$OEM_DOOR" /api/mgmt/v4/policydefinitions "$f"; done
for f in "$FORMS"/oem/offer-*.json;   do send_form oem "$OEM_DOOR" /api/mgmt/v4/contractdefinitions "$f"; done

ROUTE_NOTE="$(kubectl apply -f "$HERE/extra/tier1-download-route.yaml" 2>&1 | tail -n1)"
SETUP_LINES+=("| tier1 | \`extra/tier1-download-route.yaml\` | $ROUTE_NOTE |")

# Start every run with consent not yet given: take the consent offer away if a previous run left it.
CONSENT_OFFER=offer-consolidated-tier2-status
curl -s -m 30 -o /dev/null -X DELETE -H "Authorization: Bearer $TOKEN" \
  "$TIER1_DOOR/api/mgmt/v4/contractdefinitions/$CONSENT_OFFER"

# --- 2. Tests ------------------------------------------------------------------

echo "Running the tests..."

# Test 1: what the oem sees at tier1
SEEN="$(catalog "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID")"
if listed capacity-confirmation && listed supply-status && ! listed consolidated-tier2-status && ! listed capacity-demand; then r=pass; else r=fail; fi
record 1 "oem looks at tier1's catalog" "sees capacity-confirmation and supply-status only (plus the MVD's own samples)" "$SEEN" "$r"
DETAIL_LINES+=("- Test 1: catalog seen by oem: $SEEN")

# Test 2: direct partner gets a contract and the data
N="$(request_contract "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" supply-status "$(offer_id supply-status)" "$OEM_ID")"
wait_contract "$OEM_DOOR" "$N"
T2_CONTRACT="$C_STATE"; T2_AGREEMENT="$C_AGREEMENT"
X="$(start_transfer "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" supply-status "$T2_AGREEMENT")"
wait_transfer "$OEM_DOOR" "$X"
D_CODE=none; D_BYTES=0
[ "$T_STATE" = "STARTED" ] && download "$OEM_DOWNLOAD/$X/data"
if [ "$T2_CONTRACT" = "FINALIZED" ] && [ "$T_STATE" = "STARTED" ] && [ "$D_CODE" = "200" ]; then r=pass; else r=fail; fi
record 2 "oem contracts supply-status, transfers, downloads" "FINALIZED, STARTED, http 200" "$T2_CONTRACT, $T_STATE, http $D_CODE ($D_BYTES bytes)" "$r"
DETAIL_LINES+=("- Test 2: agreement \`$T2_AGREEMENT\`, transfer \`$X\`. $C_REASON")

# Test 3: an asset reserved for another partner
N="$(request_contract "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" capacity-demand "$(guessed_offer_id offer-capacity-demand capacity-demand)" "$TIER2_ID")"
wait_contract "$OEM_DOOR" "$N"
if [ "$C_STATE" = "TERMINATED" ]; then r=pass; else r=fail; fi
record 3 "oem asks for capacity-demand, which tier1 reserves for tier2" "TERMINATED" "$C_STATE" "$r"
DETAIL_LINES+=("- Test 3: tier1's reason: $C_REASON")

# Test 4: consent
BEFORE_LISTED=yes; listed consolidated-tier2-status || BEFORE_LISTED=no
N="$(request_contract "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" consolidated-tier2-status "$(guessed_offer_id "$CONSENT_OFFER" consolidated-tier2-status)" "$OEM_ID")"
wait_contract "$OEM_DOOR" "$N"
BEFORE_STATE="$C_STATE"; BEFORE_REASON="$C_REASON"
send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/contractdefinitions "$FORMS/tier1/consent/$CONSENT_OFFER.json"
catalog "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" >/dev/null
AFTER_LISTED=no; listed consolidated-tier2-status && AFTER_LISTED=yes
N="$(request_contract "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" consolidated-tier2-status "$(offer_id consolidated-tier2-status)" "$OEM_ID")"
wait_contract "$OEM_DOOR" "$N"
if [ "$BEFORE_LISTED" = "no" ] && [ "$BEFORE_STATE" = "TERMINATED" ] && [ "$AFTER_LISTED" = "yes" ] && [ "$C_STATE" = "FINALIZED" ]; then r=pass; else r=fail; fi
record 4 "consolidated tier-2 status, before and after consent" "before: not listed, TERMINATED; after: listed, FINALIZED" "before: listed=$BEFORE_LISTED, $BEFORE_STATE; after: listed=$AFTER_LISTED, $C_STATE" "$r"
DETAIL_LINES+=("- Test 4: before consent tier1 answered: $BEFORE_REASON. After consent: agreement \`$C_AGREEMENT\`.")

# Test 5: the other direction, tier1 fetches from the oem
SEEN="$(catalog "$TIER1_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID")"
N="$(request_contract "$TIER1_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID" capacity-demand "$(offer_id capacity-demand)" "$TIER1_ID")"
wait_contract "$TIER1_DOOR" "$N"
T5_CONTRACT="$C_STATE"; T5_AGREEMENT="$C_AGREEMENT"
X="$(start_transfer "$TIER1_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID" capacity-demand "$T5_AGREEMENT")"
wait_transfer "$TIER1_DOOR" "$X"
D_CODE=none; D_BYTES=0
[ "$T_STATE" = "STARTED" ] && download "$TIER1_DOWNLOAD/$X/data"
if [ "$T5_CONTRACT" = "FINALIZED" ] && [ "$T_STATE" = "STARTED" ] && [ "$D_CODE" = "200" ]; then r=pass; else r=fail; fi
record 5 "tier1 fetches capacity-demand from the oem" "FINALIZED, STARTED, http 200" "$T5_CONTRACT, $T_STATE, http $D_CODE ($D_BYTES bytes)" "$r"
DETAIL_LINES+=("- Test 5: catalog seen by tier1: $SEEN. Agreement \`$T5_AGREEMENT\`, transfer \`$X\`. $C_REASON")

# --- 3. Results file -----------------------------------------------------------

{
  echo "# Supply chain demo on the MVD: test results"
  echo
  echo "Run at $(date -u '+%Y-%m-%d %H:%M UTC')"
  echo
  echo "**RESULT: $PASSED of $TOTAL passed**"
  echo
  echo "| # | Test | Expected | Actual | Result |"
  echo "|---|---|---|---|---|"
  printf '%s\n' "${RESULT_LINES[@]}"
  echo
  echo "## Details"
  echo
  printf '%s\n' "${DETAIL_LINES[@]}"
  echo
  echo "## Setup"
  echo
  if [ "$SETUP_OK" = "1" ]; then echo "All forms were accepted."; else echo "Some forms FAILED, see below."; fi
  echo
  echo "| Company | Form | Outcome |"
  echo "|---|---|---|"
  printf '%s\n' "${SETUP_LINES[@]}"
  echo
  echo "Note: the downloaded bytes are the MVD's built-in sample records, not capacity or supply records."
} > "$RESULTS"

echo
echo "RESULT: $PASSED of $TOTAL passed. Details in supply-chain-demo/test-results.md"
[ "$PASSED" = "$TOTAL" ] && [ "$SETUP_OK" = "1" ]
