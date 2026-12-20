# Supply chain demo on the Minimum Viable Dataspace

A configuration-only variation of the MVD. Companies in a supply chain share capacity and supply
data, and each offer is reserved for one named partner. Nothing in the connector code or in the
MVD's own files is changed: everything here is sent to the running connectors as forms, and the
optional third company is started from a renamed copy of an existing company's files.

All names and data are made up.

## Who is who

| Name here | MVD participant | Role |
|---|---|---|
| `tier1` | `provider` | A supplier. Offers data to its customer, and holds one offer for its own supplier |
| `oem` | `consumer` | The customer. Offers its demand to `tier1` |
| `tier2` | none; added by `add-tier2.sh` | `tier1`'s supplier. Optional. Offers data to `tier1` only |

## What is in this folder

| Path | Contents |
|---|---|
| `forms/rule-expression-partner.json` | Teaches both connectors one new check, `PartnerId`: "the requester is the named company" |
| `forms/tier1/`, `forms/oem/`, `forms/tier2/` | That company's forms: `asset-*` (what it has), `rule-*` (who may use it), `offer-*` (asset + rule, on offer) |
| `forms/tier1/consent/` | One offer that is held back until the upstream supplier agrees (test 4) |
| `extra/tier1-download-route.yaml` | Gives `tier1` an address for downloading data it has contracted. The MVD only sets this up for `consumer` |
| `add-tier2.sh` | Optional. Starts a third company, `tier2`, as a copy of the MVD's `consumer` company with the name replaced |
| `run-demo.sh` | Sends the forms, runs the tests (five, or nine when `tier2` is running), writes `test-results.md` |

## Who offers what to whom

| Owner | Asset | Data model | Offered to |
|---|---|---|---|
| `tier1` | `capacity-confirmation` | `capacity-plan` | `oem` |
| `tier1` | `supply-status` | `supply-status` | `oem` |
| `tier1` | `consolidated-tier2-status` | `supply-status` | `oem`, only after consent |
| `tier1` | `capacity-demand` | `capacity-plan` | `tier2` |
| `oem` | `capacity-demand` | `capacity-plan` | `tier1` |
| `tier2` | `capacity-confirmation` | `capacity-plan` | `tier1` |
| `tier2` | `supply-status` | `supply-status` | `tier1` |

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

To add the third company and run all nine tests:

```bash
bash supply-chain-demo/add-tier2.sh
```

```bash
bash supply-chain-demo/run-demo.sh
```

`add-tier2.sh` copies the 15 files in `k8s/consumer` to `supply-chain-demo/company-tier2`, replaces
the word `consumer` with `tier2` in the copy, and starts it. The new company creates its own keys
and asks the issuer for its membership credential, exactly as the two stock companies do. It needs
about 1 GB of memory on top of the stock MVD.

## The tests

| # | Who does what | Expected |
|---|---|---|
| 1 | `oem` looks at `tier1`'s catalog | Sees `capacity-confirmation` and `supply-status`, not the other two |
| 2 | `oem` contracts `supply-status`, starts a transfer, downloads | Contract `FINALIZED`, transfer `STARTED`, download succeeds |
| 3 | `oem` asks for `capacity-demand`, reserved for `tier2` | `TERMINATED` |
| 4 | `oem` asks for `consolidated-tier2-status` before and after consent | Before: not listed, `TERMINATED`. After: listed, `FINALIZED` |
| 5 | `tier1` contracts and downloads `capacity-demand` from `oem` | Contract `FINALIZED`, transfer `STARTED`, download succeeds |

With `tier2` running:

| # | Who does what | Expected |
|---|---|---|
| 6 | `tier2` looks at `tier1`'s catalog, contracts and downloads `capacity-demand` | Sees only `capacity-demand`; `FINALIZED`, `STARTED`, download succeeds |
| 7 | `tier1` contracts and downloads `supply-status` from `tier2` | `FINALIZED`, `STARTED`, download succeeds |
| 8 | `oem` skips `tier1` and asks `tier2` for `supply-status` | Not listed, `TERMINATED` |
| 9 | `tier2` skips `tier1` and asks `oem` for `capacity-demand` | Not listed, `TERMINATED` |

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
- **Taking `tier2` away.** `kubectl delete namespace tier2` removes the third company and everything
  it holds. The other two companies are not affected.
- **`company-tier2/` and `test-results.md` are generated** and are not kept in git.
- **Everything lives in the cluster.** If the cluster is rebuilt, run the scripts again.
