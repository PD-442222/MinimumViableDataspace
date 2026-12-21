#!/usr/bin/env bash
#
# Starts the demo from a clean state. Takes about six minutes.
#
# Why this is needed: the MVD keeps nothing when the codespace (or the cluster)
# stops. Each company's database and key store come back empty, the one-off
# setup jobs do not run a second time, and the companies cannot start.
#
# What it does: clears the companies out, sets them up again from the saved
# files, adds tier2, loads the forms and runs the tests.
#
# It asks before it removes anything.
#   Removed:       everything the three companies, the issuer and the shared
#                  services hold at that moment (assets, rules, offers, signed
#                  contracts). After a stop that is nothing; in the middle of a
#                  session it is whatever was created since the last start.
#   Never touched: the files in this repository, the built software, the
#                  cluster itself.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
AREAS="consumer provider issuer mvd-common tier2"   # the namespaces that get cleared
NODE="mvd-control-plane"                            # the KinD cluster's one machine
BUILT="controlplane dataplane identity-hub issuerservice"
LOG="${TMPDIR:-/tmp}/start-demo.log"

cd "$ROOT" || exit 1
: > "$LOG"

not_ready() {
  echo
  echo "NOT READY: $*"
  echo "Details, if any, are in $LOG"
  exit 1
}

# Waits until every setup job in the cluster has finished. $1 = longest wait in seconds.
wait_for_jobs() {
  local waited=0 total open
  while [ "$waited" -lt "$1" ]; do
    total="$(kubectl get jobs -A --no-headers 2>/dev/null | wc -l)"
    open="$(kubectl get jobs -A --no-headers 2>/dev/null | grep -c -v Complete)"
    if [ "$total" -gt 0 ] && [ "$open" -eq 0 ]; then return 0; fi
    if kubectl get jobs -A --no-headers 2>/dev/null | grep -q Failed; then return 1; fi
    sleep 5
    waited=$((waited + 5))
  done
  return 1
}

# Waits until no running part is still "not ready". $1 = longest wait in seconds.
wait_for_parts() {
  local waited=0 unready
  while [ "$waited" -lt "$1" ]; do
    unready="$(kubectl get pods -A --no-headers 2>/dev/null | grep -v Completed | grep -c ' 0/')"
    if [ "$unready" -eq 0 ]; then return 0; fi
    sleep 5
    waited=$((waited + 5))
  done
  return 1
}

echo "Step 1 of 7: checks (nothing is changed)"
for tool in kubectl docker jq curl; do
  command -v "$tool" >/dev/null 2>&1 || not_ready "the tool '$tool' is missing in this terminal."
done
context="$(kubectl config current-context 2>/dev/null || true)"
[ "$context" = "kind-mvd" ] || not_ready "this terminal is connected to '${context:-nothing}', not to the demo cluster 'kind-mvd'."
kubectl get nodes >/dev/null 2>&1 || not_ready "the demo cluster does not answer yet. Wait a minute after starting the codespace, then run this again."
images="$(docker exec "$NODE" crictl images 2>/dev/null || true)"
for name in $BUILT; do
  echo "$images" | grep -q "minimumviabledataspace/$name " \
    || not_ready "the built software '$name' is not in the cluster. It has to be built and loaded again (main README, section 4.2.2)."
done
if grep -rq 'imagePullPolicy: Always' k8s; then
  not_ready "files in k8s/ still say 'imagePullPolicy: Always'. With software built here, they must say 'Never' (main README, section 4.2.2)."
fi
echo "  the demo cluster answers and the built software is in place"

echo
echo "Step 2 of 7: your go-ahead"
echo "  This removes everything the three companies, the issuer and the shared services"
echo "  hold right now (assets, rules, offers, signed contracts) and sets them up again"
echo "  from the saved files. Your files and the built software are not touched."
read -r -p "  Type yes to continue: " answer
if [ "$answer" != "yes" ]; then
  echo "Stopped. Nothing was changed."
  exit 0
fi
SECONDS=0

echo
echo "Step 3 of 7: clearing"
for area in $AREAS; do
  if kubectl get namespace "$area" >/dev/null 2>&1; then
    kubectl delete namespace "$area" --timeout=300s >> "$LOG" 2>&1 || not_ready "could not clear '$area'."
    echo "  cleared: $area"
  else
    echo "  was not there: $area"
  fi
done

echo
echo "Step 4 of 7: setting up the two stock companies and the shared services (about 3 minutes)"
applied=""
for attempt in 1 2 3; do
  if kubectl apply -k k8s >> "$LOG" 2>&1; then applied="yes"; break; fi
  echo "  the cluster was busy, trying again"
  sleep 10
done
[ -n "$applied" ] || not_ready "the set-up was not accepted by the cluster."
wait_for_jobs 600 || not_ready "the setup jobs did not finish within 10 minutes. Look at: kubectl get jobs -A"
wait_for_parts 180 || not_ready "some parts did not become ready. Look at: kubectl get pods -A"
echo "  $(kubectl get jobs -A --no-headers | wc -l) setup jobs finished, all parts ready"

echo
echo "Step 5 of 7: adding tier2 (about 1 minute)"
bash "$HERE/add-tier2.sh" >> "$LOG" 2>&1 || not_ready "tier2 did not start."
wait_for_parts 180 || not_ready "some of tier2's parts did not become ready. Look at: kubectl get pods -n tier2"
echo "  tier2 is running"

echo
echo "Step 6 of 7: loading the forms and running the tests (about 1 minute)"
bash "$HERE/run-demo.sh" >> "$LOG" 2>&1
result="$(grep '^RESULT' "$LOG" | tail -n 1)"

echo
echo "Step 7 of 7: result"
numbers="$(echo "$result" | sed -n 's/^RESULT: \([0-9][0-9]*\) of \([0-9][0-9]*\) passed.*/\1 \2/p')"
passed="${numbers%% *}"
total="${numbers##* }"
if [ -n "$numbers" ] && [ "$passed" = "$total" ]; then
  echo "READY: $passed of $total tests passed. It took $((SECONDS / 60)) min $((SECONDS % 60)) s."
  echo "Test details: supply-chain-demo/test-results.md"
else
  not_ready "the tests did not all pass (${result:-no result line found})."
fi
