#!/usr/bin/env bash
#
# Adds a third company, tier2, to a running MVD.
#
# tier2 is a copy of the MVD's own "consumer" company with the name replaced.
# Nothing in the MVD's k8s folder is changed: the copy is written to
# supply-chain-demo/company-tier2 and started from there.
#
# Safe to repeat. To take tier2 away again: kubectl delete namespace tier2

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
SOURCE="$ROOT/k8s/consumer"
COPY="$HERE/company-tier2"

command -v kubectl >/dev/null 2>&1 || { echo "Missing tool: kubectl"; exit 1; }
[ -d "$SOURCE" ] || { echo "Cannot find $SOURCE"; exit 1; }

echo "Copying the consumer company's files and replacing the name..."
mkdir -p "$COPY"
cp -r "$SOURCE/." "$COPY/"
find "$COPY" -type f -exec sed -i 's/consumer/tier2/g; s/Consumer/Tier2/g' {} +

if grep -rqi consumer "$COPY"; then
  echo "The name was not replaced everywhere. Stopping."; exit 1
fi
echo "  $(find "$COPY" -type f | wc -l) files written to supply-chain-demo/company-tier2"

echo "Starting tier2..."
kubectl apply -k "$COPY" | awk '{print $NF}' | sort | uniq -c

echo "Waiting for tier2's setup jobs, which include getting its credentials (up to 8 minutes)..."
kubectl -n tier2 wait --for=condition=complete job --all --timeout=480s

echo
echo "tier2 is running."
echo "  Identity:        did:web:identityhub.tier2.svc.cluster.local%3A7083:tier2"
echo "  Management door: http://cp.tier2.localhost"
echo "Now run: bash supply-chain-demo/run-demo.sh"
