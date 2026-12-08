# Offline payments: detecting a double-spend over the mesh

Status: research note. Nothing here ships, and none of it changes how bitchat
relays chat. The evidence is in two test files on this branch:

- `bitchatTests/Research/OfflinePaymentForkDetectionTests.swift`: a
  discrete-event model of the mesh that calls the production relay policy.
- `bitchatTests/Research/NonceReuseKeyExtractionTests.swift`: a proof, using
  `BitSecp256k1`, that a double-spend reveals the payer's key.

The note makes two protocol recommendations for spend assertions, the one
small message each payment would gossip:

1. **Re-flood a spend assertion learned through gossip sync.**
2. **Keep duplicate-relay cancellation for spend assertions, except in small
   meshes.**

## The scheme in one paragraph

Two phones with no internet can't stop a payer from spending the same money
twice; a payment is data and data copies. The scheme makes double-spending
*provable and punished* instead. The payer locks a bond on-chain while online
and commits in advance to one BIP-340 nonce per slot of a hash-chained spend
log. A receiver accepts payment #n only if it's signed with the nonce committed
for slot n. Overspending then means signing two payments for the same slot, and
two Schnorr signatures sharing a nonce reveal the key:
d = (s1 − s2) / (e1 − e2) mod n. Every receiver gossips the assertion it
received; any phone holding two conflicting ones recovers the key, and the first
one online burns the bond. Prior art: Chaum, Fiat and Naor (1988) for offline
cash that exposes double-spenders, and Ruffing, Kate and Schröder, "Liar, Liar,
Coins on Fire!" (CCS 2015), for key-extraction penalties on Bitcoin deposits.

`NonceReuseKeyExtractionTests` checks the cryptographic half. Over 32 random
keys, the signatures pass libsecp256k1's verifier, the key recovered from a
forked slot matches the payer's, and it signs a burn that verifies under the
payer's public key. Breaking the recovery formula fails every trial, and honest
payments in different slots reveal nothing.

What's left is the network half: **how long until a victim learns of the fork?**
A merchant who waits that long before handing over goods is protected. That
wait is the scheme's confirmation time, and it's what both recommendations
shorten.

## What the model measures

`ForkSim` is a discrete-event simulation with a virtual clock. It calls the
production relay policy rather than reimplementing it:

- `RelayController.decide`: per-degree TTL clamps and relay jitter.
- `BLEReceivePipeline.shouldCancelScheduledRelayForDuplicate`: dense-graph
  relay cancellation.

It mirrors origin TTL 7, gossip sync every 15 s, the 5 s initial sync on a new
link, and sync responses arriving at TTL 0 and never being relayed. Assumed,
not taken from code: a spend assertion is relayed and synced like a public
message, per-hop latency is 15–50 ms, loss is independent per delivery, and
links never saturate.

Crowds are phones scattered over a square with 30 m radio range and at most 8
links each, regenerated until connected. Each comparison below runs every
variant on the same crowds, victims and seeds. Radio cost is counted until every
phone holds both assertions, so a faster variant can't look cheaper by stopping
sooner.

## Recommendation 1: re-flood a spend assertion learned through sync

### The problem

Today, anything a phone learns through gossip sync stops there: the response
arrives at TTL 0, and `RelayController` won't relay it. The flood reaches at
most 7 hops, and dense-graph relay cancellation leaves gaps inside that range.
Past those limits, an assertion moves one hop per sync round, about 15 s each.
For chat that's fine. For a spend assertion it's the difference between a
merchant waiting 20 seconds and waiting two minutes.

### The evidence

Time until both victims know of the fork (p50 / p90 / p99), and radio sends per
phone:

| environment | production | re-flood synced |
| --- | --- | --- |
| 40 phones, 120 m | 0.7 / 25.3 / 37.6 s, 5.5 sends | 0.6 / 6.7 / 20.4 s, 6.0 sends |
| 150 phones, 250 m | 33.7 / 71.5 / 109.3 s, 5.5 sends | 6.6 / 16.8 / 24.0 s, 5.9 sends |
| 150 phones, 10% loss | 32.9 / 80.8 / 116.7 s, 5.6 sends | 6.7 / 17.3 / 32.4 s, 6.3 sends |
| 2 × 40 phones, from bridging | 33.4 / 51.0 / 72.2 s, 5.6 sends | 5.8 / 13.4 / 22.4 s, 5.9 sends |

On a 15-hop chain, where the two floods can't meet, one sync exchange plus a
re-flood reaches both victims within a 16.3 s bound. With the change switched
off, the same chain takes 83.9 s (`syncReFloodCarriesAForkBeyondFloodRangeAfterOneSyncExchange`).

### The case

- **It cuts the typical-to-slow wait (p90) by about 4× in every scenario
  tested (3.8–4.7×).** The worst case (p99) improves by 1.8–4.6×: in a
  150-phone crowd it drops from 109 s to 24 s. After two meshes reconnect, the
  fork reaches both victims within 13 s at p90 instead of 51 s. With it, a
  merchant who waits about 35 s has seen the fork in 99% of trials, in every
  scenario; without it, that wait is up to two minutes.
- **It costs 5–13% more radio traffic.** Each phone still floods each assertion
  at most once. Re-flooding doesn't add waves; it fills the gaps the first flood
  left, which sync used to fill one hop at a time.
- **It strengthens the scheme where it's weakest.** The real attack is a
  partition: pay victims in separate meshes and leave before they compare notes.
  The bond has to cover what a cheater can spend before the meshes reconnect and
  the fork spreads. Making the post-bridge spread 4× faster shrinks that window
  directly.
- **It fits the existing wire format.** The TTL isn't signed
  (`TransportConfig.swift`, the note above the rebind window). So a phone can
  re-broadcast the original signed packet with TTL reset to 7 without breaking
  the sender's signature. Dedup keys on sender, timestamp, type and payload
  digest, not TTL, so phones that already have it drop it.
- **It stays out of chat.** This is scoped to spend assertions: roughly one
  small message per payment. Re-flooding all synced chat would be a different
  and much more expensive proposal.

### What it requires

The "at most once" guarantee depends on what a phone remembers. The relay
seen-set is an LRU of 1,000 entries that expire after 5 minutes. A re-flood
arriving after that, as in the bridged case at 10 minutes, would be relayed
again by phones that have forgotten it. The model doesn't capture this: there,
phones remember forever. So the relay decision for a spend assertion must
consult the phone's assertion store, which it has to keep anyway to detect
forks, not the seen-set. With that rule, the re-flood is bounded at one
broadcast per phone per assertion by construction.

## Recommendation 2: keep relay cancellation for spend assertions, except in small meshes

### The trade-off

In a phone with more than two links, a scheduled broadcast relay is cancelled
when another neighbour relays the same packet first
(`BLEService+LinkEventsAndReception.swift`). That saves airtime in dense
crowds, but it leaves gaps: some phones never hear the flood and wait for sync.
The code already exempts fragments, voice frames and Nostr carriers because "a
leaf behind this node has no other way to get them". The question is whether
spend assertions should join that list.

### The evidence

The same paired runs, both with re-flooding on:

| environment | re-flood synced | re-flood + no cancellation | traffic |
| --- | --- | --- | --- |
| 40 phones, 120 m | 0.6 / 6.7 / 20.4 s | 0.4 / 2.1 / 9.6 s | +67% |
| 150 phones, 250 m | 6.6 / 16.8 / 24.0 s | 3.7 / 13.0 / 23.6 s | +58% |
| 150 phones, 10% loss | 6.7 / 17.3 / 32.4 s | 3.5 / 12.4 / 24.3 s | +48% |
| 2 × 40 phones, from bridging | 5.8 / 13.4 / 22.4 s | 5.6 / 7.8 / 14.2 s | +69% |

### The case for keeping cancellation by default

- **Once re-flooding is in, most of the gap is already closed.** Re-flooding
  repairs the holes cancellation leaves, one sync round after they appear.
  Turning cancellation off on top only removes that last round.
- **In large meshes the remaining gain is small, and it costs 48–58% more
  traffic.** At 150 phones the worst case (p99) barely moves: 24.0 s against
  23.6 s with no loss. With 10% loss it improves by about 8 s.
- **The model understates the cost exactly where it's largest.** It doesn't
  model airtime or congestion. In a dense crowd, cancellation exists to protect
  that shared airtime, and the extra transmissions would slow everything else,
  including chat. A cost the model can't see should count against the change,
  not for it.
- **It keeps one relay rule for all broadcast traffic in dense meshes**, which
  is simpler to reason about and to test.

### The case for exempting small meshes

- **In small meshes the gain is large.** At 40 phones, p90 falls from 6.7 s to
  2.1 s and p99 from 20.4 s to 9.6 s. That turns a confirmation wait of about
  20 seconds into about 10. The bridged scenario, built from two 40-phone
  meshes, shows the same thing: p99 drops from 22.4 s to 14.2 s.
- **The absolute cost is small.** Four extra transmissions per phone per fork,
  in a 40-phone mesh, is about 160 short messages, and spend assertions are rare
  next to chat.
- **Small meshes are where it matters most.** A market stall, a protest group
  or a village is exactly the setting where people would pay each other offline,
  and exactly where cancellation leaves the largest share of phones to wait for
  sync (at 40 phones, only about half of forks reached both victims by flood
  alone, across runs of `reportDetectionLatency`).
- **There's precedent.** Fragments and voice frames already skip cancellation
  because missing one is costly. A missed spend assertion lets a fraud through,
  which is costlier still.

### What it requires

A phone needs a local estimate of mesh size, such as the number of distinct
peers whose announces it has verified recently. It skips cancellation for spend
assertions below a threshold. The model only compares 40 and 150 phones, so the
threshold isn't calibrated yet. Sweeping mesh size in the model to find where
the traffic cost outweighs the gain is the next experiment.

## Limits of this evidence

- It's a model. Latency and loss are assumed, and links never saturate. Real
  Bluetooth in a dense crowd would be slower, which makes the case for
  recommendation 1 stronger and the case for dropping cancellation in large
  meshes weaker.
- Relay jitter comes from `RelayController`'s own randomness, so timings vary a
  few seconds between runs. The tests assert bounds, not exact values.
- Detection isn't settlement. Burning a bond, or splitting it among several
  receivers, needs on-chain machinery Bitcoin doesn't have yet. A first version
  could settle through a Cashu mint, which brings back trust in the mint.
- Committed nonces make one bug fatal: signing the same slot twice leaks the
  key. libsecp256k1's signer can't take a chosen nonce
  (`librarySignerNeverReusesANonceAcrossMessages`), so a wallet would need a
  dedicated signing path that refuses to reuse a slot.
- None of this has had review from a cryptographer.
