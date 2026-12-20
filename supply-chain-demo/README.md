# Supply chain demo on the Minimum Viable Dataspace

A configuration-only variation of the MVD. Two companies in a supply chain share capacity and
supply data, and each offer is reserved for one named partner. Nothing in the connector code or in
the MVD's own files is changed: everything here is sent to the running connectors as forms.

All names and data are made up.

## Who is who

| Name here | MVD participant | Role |
|---|---|---|
| `tier1` | `provider` | A supplier. Offers data to its customer, and holds one offer for its own supplier |
| `oem` | `consumer` | The customer. Offers its demand to `tier1` |
| `tier2` | not running | `tier1`'s supplier. Appears only as a name inside a rule |

## What is in this folder

| Path | Contents |
|---|---|
| `forms/rule-expression-partner.json` | Teaches both connectors one new check, `PartnerId`: "the requester is the named company" |
| `forms/tier1/`, `forms/oem/` | That company's forms: `asset-*` (what it has), `rule-*` (who may use it), `offer-*` (asset + rule, on offer) |
| `forms/tier1/consent/` | One offer that is held back until the upstream supplier agrees (test 4) |
| `extra/tier1-download-route.yaml` | Gives `tier1` an address for downloading data it has contracted. The MVD only sets this up for `consumer` |
| `run-demo.sh` | Sends the forms, runs five tests, writes `test-results.md` |

## Who offers what to whom

| Owner | Asset | Data model | Offered to |
|---|---|---|---|
| `tier1` | `capacity-confirmation` | `capacity-plan` | `oem` |
| `tier1` | `supply-status` | `supply-status` | `oem` |
| `tier1` | `consolidated-tier2-status` | `supply-status` | `oem`, only after consent |
| `tier1` | `capacity-demand` | `capacity-plan` | `tier2` |
| `oem` | `capacity-demand` | `capacity-plan` | `tier1` |

## The rule

Every offer carries the same two-part rule:

1. the requester holds a valid dataspace membership credential (the MVD's own check), **and**
2. the requester is the named partner (`PartnerId eq <that company's identifier>`).

The same rule is used twice in each offer: once to decide who can see the offer in the catalog,
and once to decide who can sign a contract for it. A company that is not the named partner
neither sees the asset nor can obtain it by guessing.

## Run it

Start the MVD first, following section 4 of the main [README](../README.md). In a codespace
there are no ready-made images to download, so use "4.2.2 Building from source", with Java 21.

Then, from the repository root:

```bash
bash supply-chain-demo/run-demo.sh
```

The last line reads `RESULT: 5 of 5 passed` when everything works. Details are written to
`supply-chain-demo/test-results.md`. The script can be run again and again: forms that are
already in place are reported as "already there".

## The five tests

| # | Who does what | Expected |
|---|---|---|
| 1 | `oem` looks at `tier1`'s catalog | Sees `capacity-confirmation` and `supply-status`, not the other two |
| 2 | `oem` contracts `supply-status`, starts a transfer, downloads | Contract `FINALIZED`, transfer `STARTED`, download succeeds |
| 3 | `oem` asks for `capacity-demand`, reserved for `tier2` | `TERMINATED` |
| 4 | `oem` asks for `consolidated-tier2-status` before and after consent | Before: not listed, `TERMINATED`. After: listed, `FINALIZED` |
| 5 | `tier1` contracts and downloads `capacity-demand` from `oem` | Contract `FINALIZED`, transfer `STARTED`, download succeeds |

## Things to know

- **The script removes one item.** At the start of each run it takes away the offer
  `offer-consolidated-tier2-status` at `tier1`, so that "before consent" can be tested every time.
  Test 4 then puts it back. Nothing else is deleted.
- **The downloaded records are not supply chain records.** The MVD's demo data plane always serves
  the same built-in sample records. The tests prove that the contract and the transfer work, not
  what the data looks like.
- **Consent is modelled by timing.** The consolidated asset exists from the start but has no offer.
  Publishing the offer stands for "consent given".
- **Agreements outlive offers.** Once a contract is signed, the connector keeps the asset, and
  removing the offer does not cancel contracts already signed.
- **Sign-in values.** The script reads the MVD's demo key and admin secret from the MVD's own
  files. They are public demo values and must never be used outside a local demo.
- **Everything lives in the cluster.** If the cluster is rebuilt, run the script again.
