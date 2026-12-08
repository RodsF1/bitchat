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
2. **Keep duplicate-relay cancellation for spend assertions, except in meshes
   of up to about 40 phones.**

Every number below is checked by a test that asserts it, with margin for
run-to-run variation. The test names are given next to each claim.

The structural and cryptographic tests run with the normal test suite. The
report tests simulate hundreds of meshes each (a few minutes of CPU), so they
only run when asked:

```sh
BITCHAT_RESEARCH_REPORTS=1 swift test --filter OfflinePayment
```

Each report prints its table to the test log.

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
payments in different slots reveal nothing. Because these tests build
signatures by hand, a differential test rules out bugs in that code: given the
nonce BIP-340's default signing derives, the hand-built signer reproduces
libsecp256k1's own signatures byte for byte, in 80 cases across message
lengths 0, 1, 32, 33 and 100 (`chosenNonceSignerMatchesLibsecp256k1ByteForByte`).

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
message, per-hop latency is 15–50 ms, and loss is independent per delivery.
The sensitivity section below varies these.

Crowds are phones scattered over a square with 30 m radio range and at most 8
links each, regenerated until connected. Each comparison runs every variant on
the same crowds, victims and seeds. Radio cost is counted until every phone
holds both assertions, so a faster variant can't look cheaper by stopping
sooner.

Unless stated otherwise, figures are pooled over five independent batches:
500 trials per environment, 250 for the bridged one. With 100 trials, p99 is
roughly the second-worst run and moves a lot between batches; the first draft
of this note made that mistake. Relay jitter comes from `RelayController`'s own
unseeded randomness, so reruns move the figures by a few seconds; every
assertion below held on repeated runs.

## Recommendation 1: re-flood a spend assertion learned through sync

### The problem

Today, anything a phone learns through gossip sync stops there: the response
arrives at TTL 0, and `RelayController` won't relay it. The flood reaches at
most 7 hops, and dense-graph relay cancellation leaves gaps inside that range.
Past those limits, an assertion moves one hop per sync round, about 15 s each.
For chat that's fine. For a spend assertion it's the difference between a
merchant waiting half a minute and waiting two.

### The evidence

Time until both victims know of the fork (p50 / p90 / p99), and radio sends per
phone, pooled (`reportClaimRangesAcrossIndependentBatches`):

| environment | production | re-flood synced | p90 / p99 speedup |
| --- | --- | --- | --- |
| 40 phones, 120 m | 0.7 / 25.5 / 48.0 s, 5.6 sends | 0.7 / 8.6 / 15.3 s, 6.0 sends | 3.0× / 3.1× |
| 150 phones, 250 m | 29.8 / 72.5 / 119.2 s, 5.5 sends | 6.9 / 16.3 / 30.3 s, 5.9 sends | 4.4× / 3.9× |
| 150 phones, 10% loss | 35.4 / 80.7 / 126.7 s, 5.6 sends | 7.6 / 19.7 / 34.2 s, 6.3 sends | 4.1× / 3.7× |
| 2 × 40 phones, from bridging | 32.4 / 50.4 / 73.2 s, 5.6 sends | 5.9 / 13.2 / 20.2 s, 6.0 sends | 3.8× / 3.6× |

Across individual 100-trial batches, the p90 speedup ranged 2.4–5.0× and the
p99 speedup 2.1–4.9×.

On a 15-hop chain, where the two floods can't meet, one sync exchange plus a
re-flood reaches both victims within a 16.3 s bound. With the change switched
off, the same chain takes 83.9 s (`syncReFloodCarriesAForkBeyondFloodRangeAfterOneSyncExchange`).

### The case

- **It makes the typical-to-slow wait (p90) 3× shorter in a 40-phone crowd and
  about 4× shorter in larger or reconnecting meshes.** Asserted: at least 2× in
  every batch and 2.5× pooled. The worst case (p99) improves 3.1–3.9× pooled:
  in a 150-phone crowd it drops from 119 s to 30 s.
- **It gives the scheme a usable confirmation time.** With re-flooding, 99% of
  forks reach both victims within 35 s pooled, in every environment up to 10%
  loss (asserted at 40 s). Single batches reached 43 s, and at 25% loss the
  p99 rises to 36–47 s (`reportHeavyLossTail`, asserted under 60 s). A merchant
  who waits about 45 s is covered in all of these; without re-flooding the same
  coverage takes two minutes.
- **It's cheap: 5–13% more radio traffic under the note's assumptions**
  (asserted at most 15% in every batch). Each phone still floods each
  assertion at most once (asserted: `reFloodNeedsTheAssertionStoreRatherThanTheSeenSet`).
  Re-flooding doesn't add waves; it fills the gaps the first flood left, which
  sync used to fill one hop at a time. The cost rises with slower or lossier
  links, to 18–28% in a 150-phone crowd (see the sensitivity section), because
  more phones then learn through sync and re-flood.
- **It strengthens the scheme where it's weakest.** The real attack is a
  partition: pay victims in separate meshes and leave before they compare notes.
  The bond has to cover what a cheater can spend before the meshes reconnect and
  the fork spreads. After bridging, re-flooding cuts that spread from 50 s to
  13 s at p90, which shrinks the window directly.
- **It fits the existing wire format.** The TTL isn't signed
  (`TransportConfig.swift`, the note above the rebind window). So a phone can
  re-broadcast the original signed packet with TTL reset to 7 without breaking
  the sender's signature. Dedup keys on sender, timestamp, type and payload
  digest, not TTL, so phones that already have it drop it.
- **It stays out of chat.** This is scoped to spend assertions: roughly one
  small message per payment. Re-flooding all synced chat would be a different
  and much more expensive proposal.

### What it requires: relay from the assertion store, not the seen-set

The "at most once" guarantee depends on what a phone remembers. The relay
seen-set is an LRU of 1,000 entries that expire after 5 minutes
(`TransportConfig.messageDedupMaxAgeSeconds`). A re-flood that arrives after a
phone has forgotten an assertion gets relayed again.

The model now includes that expiry. Two crowds of 40 bridged at 10 minutes,
re-flood on, 50 trials:

| relay memory | sends per phone | most broadcasts of one assertion by one phone | late re-relays |
| --- | --- | --- | --- |
| assertion store | 6.0 | 1 | 0 |
| 5-minute seen-set | 7.7 | 2 | 2,307 (about 46 per trial) |

With the 5-minute seen-set, the re-flood crossing the bridge washes back
through the mesh it came from, adding 28% traffic. Bridged at 3 minutes,
inside the window, nothing is re-relayed. So the relay decision for a spend
assertion must consult the phone's assertion store, which it keeps anyway to
detect forks. With that rule, no phone broadcast any assertion twice in any
trial, and the test asserts it.

## Recommendation 2: keep relay cancellation, except in meshes of up to about 40 phones

### The trade-off

In a phone with more than two links, a scheduled broadcast relay is cancelled
when another neighbour relays the same packet first
(`BLEService+LinkEventsAndReception.swift`). That saves airtime in dense
crowds, but it leaves gaps: some phones never hear the flood and wait for sync.
The code already exempts fragments, voice frames and Nostr carriers because "a
leaf behind this node has no other way to get them". The question is whether
spend assertions should join that list.

### The evidence

Pooled, both variants with re-flooding on:

| environment | re-flood synced | re-flood + no cancellation | p90 change | traffic |
| --- | --- | --- | --- | --- |
| 40 phones, 120 m | 0.7 / 8.6 / 15.3 s | 0.4 / 2.6 / 12.2 s | −70% | +67% |
| 150 phones, 250 m | 6.9 / 16.3 / 30.3 s | 3.4 / 11.7 / 22.8 s | −28% | +58% |
| 150 phones, 10% loss | 7.6 / 19.7 / 34.2 s | 4.3 / 14.4 / 31.4 s | −27% | +49% |
| 2 × 40 phones, from bridging | 5.9 / 13.2 / 20.2 s | 5.5 / 8.6 / 15.3 s | −35% | +67% |

Mesh size swept at constant density, 200 trials per cell
(`reportSmallMeshThresholdSweep`). p90 to both victims with → without
cancellation, and extra messages per fork (extra sends per phone × phones):

| phones | no airtime | 10 ms airtime per send | extra messages (0 / 10 ms) |
| --- | --- | --- | --- |
| 10 | 7.8 → 0.3 s | 3.7 → 0.4 s | 36 / 28 |
| 20 | 7.4 → 0.5 s | 6.0 → 0.7 s | 82 / 69 |
| 30 | 9.9 → 0.7 s | 10.2 → 0.9 s | 125 / 104 |
| 40 | 7.3 → 1.9 s | 7.1 → 0.9 s | 162 / 136 |
| 60 | 9.5 → 7.8 s | 11.0 → 8.1 s | 233 / 190 |
| 80 | 10.8 → 6.7 s | 11.1 → 6.6 s | 311 / 255 |
| 110 | 12.0 → 7.8 s | 10.3 → 7.5 s | 424 / 357 |
| 150 | 13.3 → 9.0 s | 13.2 → 9.2 s | 584 / 485 |

### Where the threshold comes from

Between 40 and 60 phones the behaviour changes regime, with or without
airtime. Up to 40 phones, dropping cancellation brings p90 from 7–10 s down to
under 2 s, a 75–95% cut: nearly every fork reaches both victims on the first
flood. From 60 phones up, p90 only falls 18–41% and stays at 6.6–9.2 s,
because the flood's 7-hop reach, not cancellation, becomes the limit. The test
asserts both sides: p90 under 3 s up to 40 phones, above 4 s from 60. The
sweep didn't test sizes between 40 and 60, so 40 is the conservative choice.

### The case for keeping cancellation by default

- **In larger meshes, the gain is real but modest, and it costs a lot more
  traffic.** At 150 phones, dropping cancellation cuts p90 by 28% and p99 by
  7.5 s, for 58% more traffic: 485–584 extra messages per fork, growing
  linearly with mesh size. The first draft of this note said the worst case
  "barely moves" in large meshes; that came from one noisy batch, and pooling
  shows otherwise. The case for keeping cancellation rests on cost, not on a
  lack of benefit.
- **Under heavy loss, large meshes get no tail benefit.** At 25% loss and 150
  phones, over 300 trials: p99 is 47.1 s with cancellation and 48.8 s without,
  and the single worst trial is 65 s against 89 s (`reportHeavyLossTail`).
  The likely reason: without cancellation, fewer phones learn through sync
  (24 per trial instead of 33), so fewer re-flood.
- **Once re-flooding is in, most of the gap is already closed.** Re-flooding
  repairs the holes cancellation leaves, one sync round after they appear.
  Re-flooding alone is a 3–4× improvement; dropping cancellation adds 18–41% at
  p90 in meshes over 40 phones.
- **The model can't see the cost that matters most.** It carries only the
  spend assertions. Cancellation exists to protect the airtime shared with
  chat, voice and media, and the extra transmissions would slow all of that.
  Airtime's effect is inconclusive. In 50-trial runs at 150 phones, the p90
  benefit of dropping cancellation shrank as airtime grew (−43% at 0 ms, −22%
  at 10 ms, −15% at 30 ms), but the 200-trial sweep showed no change at 10 ms.
  Either way, no other traffic competes in the model. A cost the model can't
  measure should count against the change.

### The case for exempting meshes of up to about 40 phones

- **That's where nearly all of the benefit is.** p90 collapses to under 2 s in
  every mesh size up to 40, with and without airtime. Pooled at 40 phones, p90
  goes from 8.6 s to 2.6 s and p99 from 15.3 s to 12.2 s.
- **That's where the cost is smallest.** 28–162 extra messages per fork, and
  spend assertions are rare next to chat.
- **That's where offline payments would happen.** A market stall, a protest
  group or a village is a mesh of tens of phones, and it's exactly where
  cancellation leaves the most phones to wait for sync: at 40 phones, only
  about half of forks reached both victims by flood alone
  (`reportDetectionLatency`).
- **There's precedent.** Fragments and voice frames already skip cancellation
  because missing one is costly. A missed spend assertion lets a fraud through,
  which is costlier still.

### What it requires

A phone needs a local estimate of mesh size, such as the number of distinct
peers whose announces it has verified recently, and skips cancellation for
spend assertions at or below 40. The model hasn't tested how accurate that
estimate needs to be, or what happens when the mesh grows past the threshold
mid-flood.

## How sensitive this is to the model's assumptions

Each assumption varied on its own, 50 paired trials per cell
(`reportSensitivityToRadioAssumptions`). p90 speedup from re-flooding, and its
traffic cost:

| assumption | 150 phones | 40 phones |
| --- | --- | --- |
| as in the note | 4.1×, +7% | 2.8×, +5% |
| latency 50–150 ms | 4.2×, +21% | 2.0×, +11% |
| latency 100–300 ms | 5.1×, +28% | 2.6×, +10% |
| 25% loss | 4.5×, +20% | 3.4×, +15% |
| airtime 10 ms per send | 4.9×, +18% | 2.7×, +10% |
| airtime 30 ms per send | 5.2×, +19% | 2.7×, +8% |
| denser: 40 m range | 4.6×, −3% | 4.1×, +5% |

Recommendation 1 holds under every assumption tested: re-flooding was at
least 2× faster at p90 in every cell. Its traffic cost is the figure that
moves: 5–13% under the note's assumptions, up to 28% with slow links in a large
crowd. Recommendation 2's threshold held with and without airtime. Dropping
cancellation was faster at p90 under every assumption but one, where it tied
(14.5 s against 14.4 s with 100–300 ms links at 150 phones). So the decision
to keep it in large meshes remains a judgement about traffic cost.

## Limits of this evidence

- **It's still a model.** Latency, loss, density and per-phone airtime are now
  varied, and the conclusions hold across them. Not modelled: competing chat,
  voice and media traffic, phones moving through the crowd (beyond one bridge),
  Bluetooth connection churn, and iOS background limits.
- **Detection isn't settlement.** Burning a bond, or splitting it among
  several receivers, needs on-chain machinery Bitcoin doesn't have yet. A first
  version could settle through a Cashu mint, which brings back trust in the
  mint. Nothing here tests settlement.
- **Committed nonces make one bug fatal**: signing the same slot twice leaks
  the key. libsecp256k1's signer can't take a chosen nonce
  (`librarySignerNeverReusesANonceAcrossMessages`), so a wallet would need a
  dedicated signing path that refuses to reuse a slot.
- **No cryptographer has reviewed the design.** The differential test shows the
  signatures in these tests are exactly BIP-340. It says nothing about whether
  the scheme around them is sound.
