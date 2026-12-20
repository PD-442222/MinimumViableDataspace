#!/usr/bin/env bash
#
# Supply chain demo on the Minimum Viable Dataspace (MVD).
#
# What it does, in order:
#   1. Sends the forms in ./forms to the companies (safe to repeat).
#   2. Runs the tests as the companies would: five between tier1 and oem,
#      and four more if the third company, tier2, is running (see add-tier2.sh).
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

# --- The companies -------------------------------------------------------------
# tier1 is the MVD's "provider", oem is the MVD's "consumer".
# tier2 is optional: a renamed copy of "consumer", added by add-tier2.sh.
TIER1_DOOR=http://cp.provider.localhost            # management door, used by tier1's own staff
OEM_DOOR=http://cp.consumer.localhost
TIER1_PARTNER_DOOR=http://controlplane.provider.svc.cluster.local:8082/api/dsp/2025-1   # door for other companies
OEM_PARTNER_DOOR=http://controlplane.consumer.svc.cluster.local:8082/api/dsp/2025-1
TIER1_ID='did:web:identityhub.provider.svc.cluster.local%3A7083:provider'
OEM_ID='did:web:identityhub.consumer.svc.cluster.local%3A7083:consumer'
TIER2_ID='did:web:identityhub.tier2.svc.cluster.local%3A7083:tier2'
TIER2_DOOR=http://cp.tier2.localhost
TIER2_PARTNER_DOOR=http://controlplane.tier2.svc.cluster.local:8082/api/dsp/2025-1
TIER2_DOWNLOAD=http://dp.tier2.localhost/api/proxy/flows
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

# fetch <asker's door> <owner's partner door> <owner's id> <asset> <asker's id> <asker's download address>
# The whole happy path: contract, transfer, download. Sets F_CONTRACT, F_TRANSFER, F_CODE, F_BYTES, F_NOTE.
fetch() {
  local n x
  n="$(request_contract "$1" "$2" "$3" "$4" "$(offer_id "$4")" "$5")"
  wait_contract "$1" "$n"
  F_CONTRACT="$C_STATE"
  x="$(start_transfer "$1" "$2" "$3" "$4" "$C_AGREEMENT")"
  wait_transfer "$1" "$x"
  F_TRANSFER="$T_STATE"
  D_CODE=none; D_BYTES=0
  [ "$T_STATE" = "STARTED" ] && download "$6/$x/data"
  F_CODE="$D_CODE"; F_BYTES="$D_BYTES"
  F_NOTE="agreement \`$C_AGREEMENT\`, transfer \`$x\`. $C_REASON"
  if [ "$F_CONTRACT" = "FINALIZED" ] && [ "$F_TRANSFER" = "STARTED" ] && [ "$F_CODE" = "200" ]; then F_OK=pass; else F_OK=fail; fi
}

# go_around <asker's door> <owner's partner door> <owner's id> <asset> <partner named in the owner's rule>
# Asks for an asset that is not in the asker's catalog, using a made-up offer id. Sets C_STATE, C_REASON.
go_around() {
  local n
  n="$(request_contract "$1" "$2" "$3" "$4" "$(guessed_offer_id "offer-$4" "$4")" "$5")"
  wait_contract "$1" "$n"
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

HAVE_TIER2=no
kubectl get namespace tier2 >/dev/null 2>&1 && HAVE_TIER2=yes

echo "Setting up the companies..."
send_form tier1 "$TIER1_DOOR" /api/mgmt/v5/celexpressions      "$FORMS/rule-expression-partner.json"
send_form oem   "$OEM_DOOR"   /api/mgmt/v5/celexpressions      "$FORMS/rule-expression-partner.json"
for f in "$FORMS"/tier1/asset-*.json; do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/assets "$f"; done
for f in "$FORMS"/tier1/rule-*.json;  do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/policydefinitions "$f"; done
for f in "$FORMS"/tier1/offer-*.json; do send_form tier1 "$TIER1_DOOR" /api/mgmt/v4/contractdefinitions "$f"; done
for f in "$FORMS"/oem/asset-*.json;   do send_form oem "$OEM_DOOR" /api/mgmt/v4/assets "$f"; done
for f in "$FORMS"/oem/rule-*.json;    do send_form oem "$OEM_DOOR" /api/mgmt/v4/policydefinitions "$f"; done
for f in "$FORMS"/oem/offer-*.json;   do send_form oem "$OEM_DOOR" /api/mgmt/v4/contractdefinitions "$f"; done
if [ "$HAVE_TIER2" = "yes" ]; then
  send_form tier2 "$TIER2_DOOR" /api/mgmt/v5/celexpressions "$FORMS/rule-expression-partner.json"
  for f in "$FORMS"/tier2/asset-*.json; do send_form tier2 "$TIER2_DOOR" /api/mgmt/v4/assets "$f"; done
  for f in "$FORMS"/tier2/rule-*.json;  do send_form tier2 "$TIER2_DOOR" /api/mgmt/v4/policydefinitions "$f"; done
  for f in "$FORMS"/tier2/offer-*.json; do send_form tier2 "$TIER2_DOOR" /api/mgmt/v4/contractdefinitions "$f"; done
fi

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
fetch "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" supply-status "$OEM_ID" "$OEM_DOWNLOAD"
record 2 "oem contracts supply-status, transfers, downloads" "FINALIZED, STARTED, http 200" "$F_CONTRACT, $F_TRANSFER, http $F_CODE ($F_BYTES bytes)" "$F_OK"
DETAIL_LINES+=("- Test 2: $F_NOTE")

# Test 3: an asset reserved for another partner
go_around "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" capacity-demand "$TIER2_ID"
if [ "$C_STATE" = "TERMINATED" ]; then r=pass; else r=fail; fi
record 3 "oem asks for capacity-demand, which tier1 reserves for tier2" "TERMINATED" "$C_STATE" "$r"
DETAIL_LINES+=("- Test 3: tier1's reason: $C_REASON")

# Test 4: consent
BEFORE_LISTED=yes; listed consolidated-tier2-status || BEFORE_LISTED=no
go_around "$OEM_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" consolidated-tier2-status "$OEM_ID"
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
fetch "$TIER1_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID" capacity-demand "$TIER1_ID" "$TIER1_DOWNLOAD"
record 5 "tier1 fetches capacity-demand from the oem" "FINALIZED, STARTED, http 200" "$F_CONTRACT, $F_TRANSFER, http $F_CODE ($F_BYTES bytes)" "$F_OK"
DETAIL_LINES+=("- Test 5: catalog seen by tier1: $SEEN. $F_NOTE")

if [ "$HAVE_TIER2" = "yes" ]; then

  # Test 6: tier2 fetches the demand tier1 places on it, and sees nothing meant for the oem
  SEEN="$(catalog "$TIER2_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID")"
  ONLY_ITS_OWN=yes
  listed capacity-demand || ONLY_ITS_OWN=no
  if listed supply-status || listed capacity-confirmation || listed consolidated-tier2-status; then ONLY_ITS_OWN=no; fi
  fetch "$TIER2_DOOR" "$TIER1_PARTNER_DOOR" "$TIER1_ID" capacity-demand "$TIER2_ID" "$TIER2_DOWNLOAD"
  if [ "$F_OK" = "pass" ] && [ "$ONLY_ITS_OWN" = "yes" ]; then r=pass; else r=fail; fi
  record 6 "tier2 fetches capacity-demand from tier1" "sees only capacity-demand; FINALIZED, STARTED, http 200" "sees only its own=$ONLY_ITS_OWN; $F_CONTRACT, $F_TRANSFER, http $F_CODE ($F_BYTES bytes)" "$r"
  DETAIL_LINES+=("- Test 6: catalog seen by tier2 at tier1: $SEEN. $F_NOTE")

  # Test 7: tier1 fetches supply-status from tier2
  SEEN="$(catalog "$TIER1_DOOR" "$TIER2_PARTNER_DOOR" "$TIER2_ID")"
  fetch "$TIER1_DOOR" "$TIER2_PARTNER_DOOR" "$TIER2_ID" supply-status "$TIER1_ID" "$TIER1_DOWNLOAD"
  record 7 "tier1 fetches supply-status from tier2" "FINALIZED, STARTED, http 200" "$F_CONTRACT, $F_TRANSFER, http $F_CODE ($F_BYTES bytes)" "$F_OK"
  DETAIL_LINES+=("- Test 7: catalog seen by tier1 at tier2: $SEEN. $F_NOTE")

  # Test 8: the oem goes around tier1 and asks tier2 directly
  SEEN="$(catalog "$OEM_DOOR" "$TIER2_PARTNER_DOOR" "$TIER2_ID")"
  HIDDEN=yes
  if listed supply-status || listed capacity-confirmation; then HIDDEN=no; fi
  go_around "$OEM_DOOR" "$TIER2_PARTNER_DOOR" "$TIER2_ID" supply-status "$TIER1_ID"
  if [ "$HIDDEN" = "yes" ] && [ "$C_STATE" = "TERMINATED" ]; then r=pass; else r=fail; fi
  record 8 "oem skips tier1 and asks tier2 for supply-status" "not listed, TERMINATED" "hidden=$HIDDEN, $C_STATE" "$r"
  DETAIL_LINES+=("- Test 8: catalog seen by oem at tier2: ${SEEN:-nothing}. tier2's reason: $C_REASON")

  # Test 9: tier2 goes around tier1 and asks the oem directly
  SEEN="$(catalog "$TIER2_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID")"
  HIDDEN=yes
  listed capacity-demand && HIDDEN=no
  go_around "$TIER2_DOOR" "$OEM_PARTNER_DOOR" "$OEM_ID" capacity-demand "$TIER1_ID"
  if [ "$HIDDEN" = "yes" ] && [ "$C_STATE" = "TERMINATED" ]; then r=pass; else r=fail; fi
  record 9 "tier2 skips tier1 and asks the oem for capacity-demand" "not listed, TERMINATED" "hidden=$HIDDEN, $C_STATE" "$r"
  DETAIL_LINES+=("- Test 9: catalog seen by tier2 at oem: ${SEEN:-nothing}. oem's reason: $C_REASON")

else
  DETAIL_LINES+=("- Tests 6 to 9 were skipped: the third company, tier2, is not running. Start it with \`bash supply-chain-demo/add-tier2.sh\`.")
  echo "Tests 6 to 9 skipped: tier2 is not running (see add-tier2.sh)"
fi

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
