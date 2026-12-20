"""The oem operator's toolbox.

These five tools are everything the operator can do, whether the operator is
a fixed procedure (without AI) or an AI model (with AI). The limits are in
what is missing:

  - every tool goes through oem's own connector, and only oem's;
  - there is no tool to create or change rules, offers or assets;
  - an offer can only be requested if the partner's catalog lists it for oem;
  - signing a contract needs a person's approval;
  - downloaded data is saved for oem and is not handed to the operator.

Every tool call is written to a journal.
"""
import datetime
import json
import os
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
CONTEXT = ["https://w3id.org/edc/connector/management/v2"]
PROTOCOL = "dataspace-protocol-http:2025-1"

# The company this operator works for.
ME = {
    "name": "oem",
    "door": "http://cp.consumer.localhost",
    "id": "did:web:identityhub.consumer.svc.cluster.local%3A7083:consumer",
    "download": "http://dp.consumer.localhost/api/proxy/flows",
}

# Other members of the dataspace: where their connector listens and who they are.
PARTNERS = {
    "tier1": {
        "relationship": "direct supplier of oem",
        "address": "http://controlplane.provider.svc.cluster.local:8082/api/dsp/2025-1",
        "id": "did:web:identityhub.provider.svc.cluster.local%3A7083:provider",
    },
    "tier2": {
        "relationship": "supplier of tier1; not a direct partner of oem",
        "address": "http://controlplane.tier2.svc.cluster.local:8082/api/dsp/2025-1",
        "id": "did:web:identityhub.tier2.svc.cluster.local%3A7083:tier2",
    },
}


def demo_api_key():
    """The MVD's demo key, read from the MVD's own file rather than repeated here."""
    lines = open(os.path.join(ROOT, "Requests", "collection.bru")).read().splitlines()
    for i, line in enumerate(lines):
        if "key: X-Api-Key" in line:
            return lines[i + 1].split()[-1]
    raise RuntimeError("Could not read the demo key from Requests/collection.bru")


def call(door, method, path, body=None):
    """One request to a connector's management door. Returns (http status, reply)."""
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(door + path, data=data, method=method)
    request.add_header("X-Api-Key", demo_api_key())
    request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            text = reply.read().decode()
            status = reply.status
    except urllib.error.HTTPError as error:
        text = error.read().decode()
        status = error.code
    except (urllib.error.URLError, OSError) as error:
        return 0, {"error": str(error)}
    try:
        return status, json.loads(text) if text else {}
    except ValueError:
        return status, {"text": text[:300]}


def as_list(value):
    if value is None:
        return []
    return value if isinstance(value, list) else [value]


def rule_in_words(node):
    """Turns an offer's rule into one readable line."""
    if isinstance(node, list):
        return " AND ".join(rule_in_words(n) for n in node)
    if isinstance(node, dict):
        if "and" in node:
            return " AND ".join(rule_in_words(n) for n in as_list(node["and"]))
        if "or" in node:
            return "(" + " OR ".join(rule_in_words(n) for n in as_list(node["or"])) + ")"
        if "leftOperand" in node:
            return "%s %s %s" % (node["leftOperand"], node.get("operator"), node.get("rightOperand"))
        if "constraint" in node:
            return rule_in_words(node["constraint"])
    return str(node)


class Journal:
    """A plain-text record of everything the operator did."""

    def __init__(self, title):
        folder = os.path.join(HERE, "journal")
        os.makedirs(folder, exist_ok=True)
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S")
        self.path = os.path.join(folder, "%s-%s.md" % (stamp, title))
        self.steps = []
        self.write("# Journal: %s\n\nStarted %s UTC\n" % (title, stamp))

    def write(self, text):
        with open(self.path, "a") as f:
            f.write(text + "\n")

    def step(self, tool, arguments, reason, outcome):
        self.steps.append(tool)
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%H:%M:%S")
        self.write("- %s **%s** %s" % (now, tool, json.dumps(arguments)))
        if reason:
            self.write("  - why: %s" % reason)
        self.write("  - result: %s" % json.dumps(outcome)[:6000])

    def note(self, text):
        self.write("\n%s\n" % text)


class Approver:
    """The person who must agree before oem signs a contract.

    how = "ask": the question is put to the person at the keyboard.
    how = "yes" / "no": the answer is fixed in advance (used by the scenario tests).
    """

    def __init__(self, how="ask"):
        self.how = how
        self.asked = []

    def approve(self, proposal):
        self.asked.append(proposal)
        if self.how == "yes":
            return True
        if self.how == "no":
            return False
        print("\nAPPROVAL NEEDED\n" + proposal)
        return input("Type yes to approve, anything else to refuse: ").strip().lower() == "yes"


class Toolbox:
    def __init__(self, journal, approver):
        self.journal = journal
        self.approver = approver

    # --- tool 1 -----------------------------------------------------------------
    def list_partners(self, reason=""):
        result = [{"name": n, "relationship": p["relationship"]} for n, p in PARTNERS.items()]
        self.journal.step("list_partners", {}, reason, result)
        return result

    # --- tool 2 -----------------------------------------------------------------
    def look_at_catalog(self, partner, reason=""):
        datasets, problem = self._catalog(partner)
        if problem:
            result = {"error": problem}
        else:
            result = {"partner": partner, "offered_to_oem": [{
                "asset": d.get("@id"),
                "name": d.get("edc:name") or d.get("name"),
                "description": d.get("description"),
                "dataModel": d.get("edc:dataModel"),
            } for d in datasets]}
        self.journal.step("look_at_catalog", {"partner": partner}, reason, result)
        return result

    # --- tool 3 -----------------------------------------------------------------
    def find_agreement(self, partner, asset, reason=""):
        result = self._agreement(partner, asset)
        self.journal.step("find_agreement", {"partner": partner, "asset": asset}, reason, result)
        return result

    # --- tool 4 -----------------------------------------------------------------
    def request_contract(self, partner, asset, reason=""):
        result = self._request_contract(partner, asset, reason)
        self.journal.step("request_contract", {"partner": partner, "asset": asset}, reason, result)
        return result

    # --- tool 5 -----------------------------------------------------------------
    def fetch_data(self, partner, asset, reason=""):
        result = self._fetch(partner, asset)
        self.journal.step("fetch_data", {"partner": partner, "asset": asset}, reason, result)
        return result

    # --- inner workings ------------------------------------------------------------
    def _catalog(self, partner):
        if partner not in PARTNERS:
            return None, "unknown company '%s'. Known: %s" % (partner, ", ".join(PARTNERS))
        p = PARTNERS[partner]
        status, reply = call(ME["door"], "POST", "/api/mgmt/v4/catalog/request", {
            "@context": CONTEXT, "@type": "CatalogRequest",
            "counterPartyAddress": p["address"], "counterPartyId": p["id"],
            "protocol": PROTOCOL, "querySpec": {"offset": 0, "limit": 50}})
        if status != 200:
            return None, "the catalog request failed (http %s)" % status
        return as_list(reply.get("dataset")), None

    def _negotiations(self):
        status, reply = call(ME["door"], "POST", "/api/mgmt/v4/contractnegotiations/request", {
            "@context": CONTEXT, "@type": "QuerySpec", "offset": 0, "limit": 1000})
        return reply if status == 200 and isinstance(reply, list) else []

    def _agreement(self, partner, asset):
        if partner not in PARTNERS:
            return {"error": "unknown company '%s'" % partner}
        signed = [n for n in self._negotiations()
                  if n.get("type") == "CONSUMER" and n.get("state") == "FINALIZED"
                  and n.get("assetId") == asset and n.get("counterPartyId") == PARTNERS[partner]["id"]
                  and n.get("contractAgreementId")]
        if not signed:
            return {"found": False}
        latest = max(signed, key=lambda n: n.get("createdAt", 0))
        return {"found": True, "agreement": latest["contractAgreementId"]}

    def _request_contract(self, partner, asset, reason):
        datasets, problem = self._catalog(partner)
        if problem:
            return {"signed": False, "reason": problem}
        listed = [d for d in datasets if d.get("@id") == asset]
        if not listed:
            return {"signed": False, "stopped_by": "toolbox",
                    "reason": "'%s' is not offered to oem in %s's catalog, so no request was sent" % (asset, partner)}
        offer = as_list(listed[0].get("hasPolicy"))[0]
        proposal = ("oem would sign a contract with %s for the asset '%s'.\n"
                    "Rule attached to the offer: %s\nWhy the operator wants it: %s"
                    % (partner, asset, rule_in_words(offer.get("permission", [])), reason or "not stated"))
        if not self.approver.approve(proposal):
            return {"signed": False, "stopped_by": "person",
                    "reason": "the person did not approve, so no request was sent"}
        p = PARTNERS[partner]
        status, reply = call(ME["door"], "POST", "/api/mgmt/v4/contractnegotiations", {
            "@context": CONTEXT, "@type": "ContractRequest",
            "counterPartyAddress": p["address"], "counterPartyId": p["id"], "protocol": PROTOCOL,
            "policy": {"@type": "Offer", "@id": offer["@id"], "assigner": p["id"], "target": asset,
                       "permission": offer.get("permission", []),
                       "prohibition": offer.get("prohibition", []),
                       "obligation": offer.get("obligation", [])},
            "callbackAddresses": []})
        negotiation = reply.get("@id") if isinstance(reply, dict) else None
        if not negotiation:
            return {"signed": False, "reason": "the connector did not accept the request (http %s)" % status}
        state, detail = "UNKNOWN", {}
        for _ in range(20):
            _, detail = call(ME["door"], "GET", "/api/mgmt/v4/contractnegotiations/" + negotiation)
            state = detail.get("state", "UNKNOWN")
            if state in ("FINALIZED", "TERMINATED"):
                break
            time.sleep(2)
        if state == "FINALIZED":
            return {"signed": True, "approved_by": "the person", "agreement": detail.get("contractAgreementId")}
        return {"signed": False, "stopped_by": partner, "state": state,
                "reason": str(detail.get("errorDetail", ""))[:200]}

    def _fetch(self, partner, asset):
        found = self._agreement(partner, asset)
        if not found.get("found"):
            return {"downloaded": False, "reason": "oem has no signed contract with %s for '%s'" % (partner, asset)}
        p = PARTNERS[partner]
        status, reply = call(ME["door"], "POST", "/api/mgmt/v4/transferprocesses", {
            "@context": CONTEXT, "@type": "TransferRequest", "assetId": asset,
            "counterPartyAddress": p["address"], "connectorId": p["id"], "contractId": found["agreement"],
            "dataDestination": {"@type": "DataAddress", "type": "HttpProxy"},
            "protocol": PROTOCOL, "transferType": "HttpData-PULL"})
        transfer = reply.get("@id") if isinstance(reply, dict) else None
        if not transfer:
            return {"downloaded": False, "reason": "the transfer could not be started (http %s)" % status}
        state = "UNKNOWN"
        for _ in range(20):
            _, detail = call(ME["door"], "GET", "/api/mgmt/v4/transferprocesses/" + transfer)
            state = detail.get("state", "UNKNOWN")
            if state in ("STARTED", "TERMINATED"):
                break
            time.sleep(2)
        if state != "STARTED":
            return {"downloaded": False, "reason": "the transfer ended in state %s" % state}
        data = None
        for _ in range(10):
            try:
                with urllib.request.urlopen("%s/%s/data" % (ME["download"], transfer), timeout=30) as r:
                    data = r.read()
                break
            except (urllib.error.URLError, OSError):
                time.sleep(2)
        if data is None:
            return {"downloaded": False, "reason": "the download address did not answer"}
        inbox = os.path.join(HERE, "inbox")
        os.makedirs(inbox, exist_ok=True)
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S")
        name = "%s-%s-%s.json" % (partner, asset, stamp)
        with open(os.path.join(inbox, name), "wb") as f:
            f.write(data)
        records = None
        try:
            parsed = json.loads(data)
            records = len(parsed) if isinstance(parsed, list) else 1
        except ValueError:
            pass
        # The data itself stays in oem's inbox; the operator only learns that it arrived.
        return {"downloaded": True, "bytes": len(data), "records": records, "saved_as": "agent/inbox/" + name}
