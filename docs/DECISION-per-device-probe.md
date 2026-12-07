# Decision: what the upload probe can honestly say about a per-device cap (audit 3.2)

Status: decided and implemented (audit 3.2). Written before the code so the choice is visible; the implementation follows this text.

## The problem

`upload_limit_exists()` returns true when `data/qos.devices.up` has records, so a hotspot with only per-device upload caps is treated as probeable. The probe then measures the police at the global pref (`data/offload.pref`, else 999), where no node exists in that setup, and writes:

```
verdict=inconclusive
reason=no police node at pref 999
```

That is a permanent reading, not a transient one. A user who caps one device's upload gets an "inconclusive" that reads like a fault, and never a reading about the cap they actually set. Nothing is falsely claimed, but nothing is answered either, and the wording suggests breakage where there is none.

## Why a fraction cannot be the answer

The global probe compares police bytes to interface bytes over a window: police `Sent` over interface RX is the share of the hotspot's upload that the police saw, and that share is the fraction the verdict uses. For a single device that denominator does not exist:

- interface RX is the total of every client, so a per-device police compared to it is meaningless, and the number would fall as more clients join.
- the police `Sent` counter for that device is the only per-device figure available, and comparing it to itself yields 100% by construction.

So a per-device cap cannot have a fraction. Any implementation that produced one would be inventing a denominator.

## What the probe can honestly say

For a per-device cap, four facts are available from `tc` and the module's own records, and all four are readable:

1. **The node exists** at the recorded pref, matched to that device's address (the filter is present, with the recorded rate).
2. **The rate is the configured one** (`rate` in the filter equals the device's recorded rate).
3. **It is moving traffic**: `Sent` bytes and packets advanced over the window.
4. **It is dropping or not**: the dropped-packet counter advanced over the same window.

That is a state report, not an enforcement verdict, and it should be labelled as one. The honest output is therefore:

```
verdict=per-device
device=<ip> pref=<n> rate=<kbps>kbit/s
police: <bytes> B seen, <pkts> dropped, over <n>s
state: limiting | not-limiting | idle
```

with these rules:

- `limiting` when dropped packets advanced, `not-limiting` when traffic advanced with no drops, `idle` when no traffic advanced.
- A missing node at the recorded pref is a real fault and may say so, because the module's own record says it should be there.
- No fraction field, no `enforced`/`bypassed` words, no comparison to interface bytes.

## The rule that makes this a decision

**A cap that cannot be judged must not read as a fault.** "Inconclusive: no police node at pref 999" is a fault-shaped sentence about a healthy setup. The new output must read as a statement about the device's cap, and the status line and doctor must not render it as a warning.

## Where the change lands

- `scripts/datapath_probe.sh`: when no global limit exists but per-device records do, probe each device's node (or the one named by an argument) and write the state report instead of returning the pref-999 inconclusive. Signature already carries the device count, so the supervisor re-probes when the set changes.
- `scripts/common.sh`: the honesty rendering and `status` learn the `per-device` verdict, and must not label it stale, unverified or failed.
- `scripts/doctor.sh`: report per-device caps as OK with their state, WARN only when the node is missing or the rate differs from the record.
- Tests: `tests/test_probe.sh` for the three states and the missing-node case, `tests/test_honesty.sh` for the wording, `tests/test_qos.sh` for the doctor lines.

## Open question for George, if he cares

Whether a per-device cap should also get a "did it hold" answer measured from the client side (a speed test on the device itself), which is the only way to judge a per-device cap properly. That is a product question, not this fix.
