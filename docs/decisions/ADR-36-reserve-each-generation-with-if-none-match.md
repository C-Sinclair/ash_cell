# ADR-36 — Reserve each lease generation with If-None-Match

**Status:** accepted
**Date:** 2026-12-01
**Deciders:** Conor Sinclair
**Relates to:** `AshCell.Lease`, `AshCell.LeaseRenewer`, `AshCell.Branch`, [ADR-08](ADR-08-fence-by-shared-txid.md), [ADR-32](ADR-32-release-a-lease-by-conditional-write.md), [ADR-35](ADR-35-measure-lease-expiry-on-the-store-clock.md)

## The decision

`AshCell.Lease.claim/4` takes a cell from nobody, or from an expired or released owner, by first creating `cells/<cell>/generations/<n>` with `If-None-Match: *`, where `n` is one past the highest generation it has seen. Only the node that creates the marker goes on to write `lease.json`. `AshCell.Lease.renew/3`, and a claim that renews its own lease, check after writing `lease.json` that no marker for the next generation exists, and answer `{:error, {:held_by, owner}}` if one does.

## Context

`AshCell.Lease` took an expired or released lease, and renewed one, with `If-Match` on `lease.json`. That needs the store to compare the ETag and write in one step. Neon Object Storage does not. `scripts/conditional_writes_check.exs` sent 20 concurrent `If-Match` PUTs from one ETag to a Neon bucket, and between 6 and 19 succeeded in each of three runs. Two concurrent PUTs both succeeded every time. Neon refuses a single stale `If-Match` correctly, and its `If-None-Match: *` let exactly one of 20 concurrent creates through in every run. Hetzner Object Storage reports that it does not support conditional writes on versioned buckets, and one user reports it accepting a second `If-None-Match: *` create.

With a non-atomic `If-Match`, two nodes racing for an expired lease could both be granted it. The txid fence (ADR-08) still kept the bucket consistent, because snapshots are created with `If-None-Match`. The node that lost at its next shipment lost every commit it had acknowledged since its last one.

## Options considered

### Option A — require an atomic If-Match

Refuse stores that fail the concurrent check. No code change, but it rules out Neon, which DataLite and Ompli use.

### Option B — read back after writing

Write `lease.json`, then read it and check that it holds this owner's body. Two writers can each read their own write before the other lands, so both still win.

### Option C — a marker per generation, created with If-None-Match (taken)

A generation is reserved by creating its marker. Creation is the one conditional write every store checked so far applies atomically, so two racers can never both reserve the same generation. Renewal stays an `If-Match` write, which stops an old owner in the common case, and the check for the next generation's marker stops one whose write the store let through.

## Decision and why

Option C. It changes only `AshCell.Lease`, needs no migration, and adds one GET to each renewal.

- **Which generation to try.** One past the larger of the `generation` counter and the generation in the `lease.json` just read. The counter is only a hint now, because it is written after the claim succeeds.
- **A node that dies mid-claim.** A marker stores its creator's `ttl_ms`. A taker that finds the marker already there reads it: its own owner means a retry of its own claim, a live marker means another racer won, and a marker past its TTL on the store's clock (ADR-35) was left by a node that never finished, so the taker moves to the next generation. It tries three generations before answering `{:error, :generation_contended}`.
- **A winner whose lease write is refused.** It deletes its marker and reports the lease's holder, so the marker does not fence the owner it lost to.
- **Renewal.** The check after the write catches a takeover whose marker was created before the renewal finished. A takeover that starts after the check is caught by the next renewal, whose `If-Match` is then stale.
- **Branches.** `AshCell.Branch.drop/2` deletes a branch's markers with its snapshots.

## Consequences

- **What it rules out.** Two nodes both granted the same expired or released lease, on a store whose `If-Match` is not atomic.
- **What it makes worse.** One more GET per renewal and per renewing claim, and one more PUT per takeover. A marker left by a node that died mid-claim fences the previous owner at its next renewal, which the previous owner had in any case lost.
- **What stays open.** A store that also fails atomic `If-None-Match` is still unsafe. The script reports that as a failure.

## Evidence

- `test/lease_race_test.exs` runs against a store whose `If-Match` header is removed before signing. Ten concurrent claims of an expired lease, and of a released one, let exactly one through. A displaced owner's renewal answers `{:held_by, successor}`. The three race tests failed on the previous `AshCell.Lease`, where all ten racers won.
- On 2026-12-01, ten concurrent `Lease.claim/4` calls on an expired lease in a Neon Object Storage bucket in `eu-central-1` let exactly one through in each of three rounds, and the stale owner's renewal answered `{:held_by, winner}`.
