## Common producer/consumer interface (README "The transport interface").
##
## A transport-AGNOSTIC surface both lossless shared-memory models sit behind, so
## the transport is a swappable config/compile choice and never a rewrite. This
## file provides the **SET** implementation (the transport a head-to-head
## benchmark against the ring selected, see `benchmarks/bench_transports.nim`);
## a ring implementation exposes the same shape from `nim-shm-queue`.
##
## The interface owns the *lifecycle* so a well-formed parent cannot end up with a
## producer and no consumer (closing the LF-2 gap where a hand-rolled host forgets
## to register the consumer):
##
##   host:  startHost(dir, runId)  ->  path0  ->  collectFinal(bound)
##          (close admission, drain, union; then growthFailures)
##          ->  finish()   (mark-gone + detach)
##   prod:  attachProducer(path0)  ->  emit(blob)*  ->  detach()
##
## Serialization-free hot path: `emit` takes an opaque `openArray[byte]` and
## copies it straight into the intern arena — no codec, no heap allocation. The
## element key/value codec is io-mon's Layer 2/3, above this surface.

import std/times
import ../shm_gset
# `collectFinal` takes a `Duration`; re-exported so a host need not import
# std/times to call it.
export times.Duration, times.initDuration
export shm_gset.ShmGSet, shm_gset.IdentityKey
export shm_gset.AttachFailure, shm_gset.ResetStatus, shm_gset.FinalUnion
export shm_gset.ShmGSetLayoutRevision, shm_gset.shardLayoutRevision

type
  EmitStatus* = enum
    ## The producer-side outcome, unified across transports. The SET never
    ## returns a "spilled to file" outcome — it grows instead (LF-5).
    emInserted     ## a NEW element was published into the set
    emExists       ## the element was already present (idempotent no-op)
    emConsumerGone ## the host/consumer marked itself gone (LF-4 fast-fail)
    emOversize     ## element exceeds the producer's hard cap ⇒ `mcIncomplete`
    emSaturated    ## the element could not be published (growth failed, the newest
                   ## shard will not map, or a no-grow insert found shard0 full):
                   ## the growth-failure counter was bumped. SIGNALLED, never a
                   ## silent drop
    emUnavailable  ## not attached (LF-2 fail-fast / portable no-op arm)

  SetProducerT*[K] = object
    ## Producer-side handle over an attached shard chain.
    s: ShmGSetT[K]
    maxElementBytes: int   ## 0 == unlimited; the SET's growth absorbs oversize
                           ## (LF-5), so a nonzero cap is only for a transport
                           ## that genuinely cannot frame an element.

  SetHostT*[K] = object
    ## Consumer/host-side lifecycle owner (create → path0 → `collectFinal` →
    ## `finish`).
    s: ShmGSetT[K]

  SetProducer* = SetProducerT[IdentityKey]
  SetHost* = SetHostT[IdentityKey]

# --- producer side ----------------------------------------------------------

proc attachProducerT*[K](path0: string; policy: typedesc[K];
    maxElementBytes = 0): SetProducerT[K] =
  ## Attach a producer to a host-created chain via shard0's well-known path
  ## (`REPRO_MONITOR_DEP_SHM`). `maxElementBytes = 0` means unlimited (the SET
  ## grows to fit any element); a nonzero cap makes `emit` report `emOversize`
  ## for elements it must refuse — the `mcIncomplete` path.
  result.maxElementBytes = maxElementBytes
  result.s = attachSetT(path0, K)

proc available*[K](p: SetProducerT[K]): bool = p.s.available

proc attachFailure*[K](p: SetProducerT[K]): AttachFailure = p.s.attachFailure
  ## WHY this producer is unavailable, when it is. Deliberately a QUERY rather
  ## than a new `EmitStatus` value: `EmitStatus` is matched exhaustively by
  ## consumers (io-mon's `writer.nim` and `fs_snoop.nim` both `case` over it
  ## without an `else`), so adding a value there would break every consumer's
  ## build rather than inform it — the opposite of a diagnostic. The emit
  ## behaviour is unchanged and still conservative: an unavailable producer
  ## reports `emUnavailable` exactly as before, and this only makes the reason
  ## LEGIBLE.
  ##
  ## `afLayoutSkew` is the one that matters operationally: it means this build
  ## and the chain's writer disagree about the on-disk header layout, i.e. some
  ## binary in the deployment was not rebuilt. Pair it with `shardLayoutRevision
  ## (path0)` versus `ShmGSetLayoutRevision` for the two revision numbers.

proc emit*[K](p: var SetProducerT[K]; blob: openArray[byte]): EmitStatus =
  ## Idempotent, non-blocking, serialization-free insert. Maps the SET's insert
  ## outcome onto the transport-agnostic `EmitStatus`. A re-observed element is
  ## a probe that finds it present and writes nothing (`emExists`), so
  ## backpressure never arises.
  ##
  ## Admission-checked (`insertIfConsumerAlive`): once the host has closed
  ## admission (`collectFinal`, `markConsumerGone`, `finish`, the pool's
  ## `release`) it returns `emConsumerGone` and publishes nothing, a duplicate
  ## included, and an emit admitted before the close is one `collectFinal`
  ## waits for. A refusal is counted, so a final union taken after it reports
  ## itself incomplete: the refused element may not be in it. A refused
  ## duplicate counts too, so the rule can only under-claim, never
  ## over-claim. The same holds for
  ## an emit whose generation the host has recycled (`reset`) under it.
  if not p.s.available: return emUnavailable
  if p.maxElementBytes > 0 and blob.len > p.maxElementBytes:
    return emOversize
  var gone = false
  let st = p.s.insertIfConsumerAlive(blob, gone)
  if gone: return emConsumerGone
  case st
  of isInserted: emInserted
  of isExists: emExists
  of isSaturated: emSaturated
  of isUnavailable: emUnavailable

proc emitNoGrow*[K](p: var SetProducerT[K]; blob: openArray[byte]): EmitStatus =
  ## Async-signal-safe `emit` that never grows the chain (see `insertNoGrow`),
  ## for a producer that publishes one pre-encoded element from a signal
  ## handler or with no file descriptor left. When shard0 cannot take the
  ## element, it bumps the growth-failure counter and returns `emSaturated`,
  ## which a consumer grades incomplete exactly like a failed growth.
  ##
  ## Admission-checked like `emit` (`insertNoGrowIfConsumerAlive`: atomics on
  ## shard0's copied mapping only, so still signal-safe). An element published
  ## after the consumer took its final union would be in no union and in no
  ## counter, so once admission is closed this returns `emConsumerGone` too,
  ## and the refusal is counted as `emit`'s is.
  if p.maxElementBytes > 0 and blob.len > p.maxElementBytes:
    return emOversize
  var gone = false
  let st = p.s.insertNoGrowIfConsumerAlive(blob, gone)
  if gone: return emConsumerGone
  case st
  of isInserted: emInserted
  of isExists: emExists
  of isSaturated: emSaturated
  of isUnavailable: emUnavailable

proc detach*[K](p: var SetProducerT[K]) = p.s.detach()

# --- consumer / host side ---------------------------------------------------

proc startHostT*[K](dir, runId: string; policy: typedesc[K];
    appId = "io-mon"; shard0Cap = 1024;
    shard0ArenaCap = 256 * 1024; chainBudgetBytes = 0'u64): SetHostT[K] =
  ## Create shard0 (the well-known anchor) and register this process as the live
  ## consumer. Hand `path0` to producers via `REPRO_MONITOR_DEP_SHM`. `appId`
  ## scopes the cross-restart reaper so one app never reaps another's segments
  ## (defaults to `"io-mon"`; a different consumer, e.g. reprobuild/codetracer,
  ## passes its own tag).
  ## `chainBudgetBytes` bounds the chain's total shard bytes (0 = none); see
  ## `createSetT`.
  result.s = createSetT(dir, appId, runId, K, shard0Cap = shard0Cap,
    shard0ArenaCap = shard0ArenaCap, chainBudgetBytes = chainBudgetBytes)

proc available*[K](h: SetHostT[K]): bool = h.s.available
proc path0*[K](h: SetHostT[K]): string = h.s.path0
proc runId*[K](h: SetHostT[K]): string = h.s.runId
  ## The chain's run identity, read back from shard0's HEADER (never from the
  ## file name). A host that recycles a chain re-stamps this field, so it — not
  ## the anchor's name — is what any consumer or reaper attributes evidence to.

iterator items*[K](h: var SetHostT[K]): seq[byte] =
  ## Single-threaded merged distinct set (README "The single-threaded union
  ## reader"). NOT the final union while a producer may still be attached: an
  ## emit can publish into a slot this walk has already passed. The union that
  ## is evidence is `collectFinal`'s.
  for e in h.s.items: yield e

proc collectFinal*[K](h: var SetHostT[K]; bound: Duration): FinalUnion =
  ## The final union, the depfile's source of truth: close admission (every
  ## `emit`/`emitNoGrow` that starts afterwards returns `emConsumerGone`),
  ## drain (wait up to `bound` until the producer registry shows no live
  ## producer and no insert is in flight), then walk every shard once. The
  ## elements come back either way; `complete` is false when the drain did not
  ## finish within `bound` or an emit was refused under this generation (its
  ## element is missing), and the caller then reports the evidence as
  ## incomplete (`mcIncomplete`), never as final. Read `growthFailures` after
  ## it, as before. `finish` follows; see `shm_gset.collectFinal`.
  h.s.collectFinal(bound)

proc snapshot*[K](h: var SetHostT[K]): seq[seq[byte]] = h.s.snapshot()
proc growthFailures*[K](h: var SetHostT[K]): uint64 = h.s.growthFailures()
proc shardCount*[K](h: var SetHostT[K]): int = h.s.shardCount()
proc claimedSlots*[K](h: var SetHostT[K]): uint64 = h.s.claimedSlots()

proc generation*[K](h: SetHostT[K]): uint64 = h.s.generation
  ## The chain's generation: 1 when created, one more per successful `reset`.

proc attachedProducers*[K](h: SetHostT[K]): int = h.s.attachedProducers
  ## Producers that could still be mid-insert — the predicate `reset` refuses
  ## on, exposed so a pool can ask before trying.

proc untrackedProducers*[K](h: SetHostT[K]): int = h.s.untrackedProducers
  ## Of those, how many attached when the producer registry was full. Nonzero is
  ## what makes a refusal possibly PERMANENT (`rsProducersUntracked`) rather
  ## than transient, so a pool should retire the chain instead of retrying it.

proc producerAttaches*[K](h: SetHostT[K]): uint64 = h.s.producerAttaches
  ## Producers that successfully attached under the current generation. Zero
  ## alongside an empty set, for an action that spawned processes, is the
  ## fingerprint of a version-skewed producer — see `shm_gset.producerAttaches`.

proc markConsumerGone*[K](h: var SetHostT[K]) =
  ## End the ACTION without ending the host: late producers fast-fail with
  ## `emConsumerGone`, but the chain stays mapped and recyclable. This is the
  ## first half of what `finish` does, split out because recycling needs the
  ## quiesce without the teardown. It closes admission WITHOUT waiting for an
  ## emit already admitted, so it is not how the evidence is taken: that is
  ## `collectFinal`, which closes admission itself and then drains.
  h.s.markConsumerGone()

proc reset*[K](h: var SetHostT[K]; runId: string): ResetStatus =
  ## Recycle this chain into a FRESH empty set, reusing the mapped shards, and
  ## re-stamp it with `runId`. Consumer-only. Requires quiescence.
  ##
  ## The status is RETURNED rather than the first design's bare `proc ... )`,
  ## because the operation's defining property is that it can REFUSE: with a
  ## live attached producer it returns `rsBusyProducers` and changes nothing.
  ## A refusal a caller cannot see is a precondition nobody enforces, which is
  ## the failure mode the quiescence check exists to close, so the result is
  ## not `discardable` either.
  h.s.reset(runId)

when shmGSetSupported and defined(shmGSetScheduleHooks):
  proc forceGenerationForTest*[K](h: var SetHostT[K]; g: uint64) =
    ## TEST-ONLY seam (`-d:shmGSetScheduleHooks`), the host-side pass-through of
    ## `shm_gset.forceGenerationForTest`. It exists so the recycling POOL's
    ## `rsGenerationExhausted` policy is reachable in a test instead of after
    ## 4.29e9 real recycles. Compile-time gated, so it cannot ship.
    h.s.forceGenerationForTest(g)

proc markRetired*[K](h: var SetHostT[K]) =
  ## Mark the chain RETIRED in shard0's header, so no producer links a new
  ## shard into it. Retirement is final: `reset` does not clear the mark. The
  ## caller holds the chain lock (`lockChain(h.path0)`) and unlinks the chain's
  ## files before it releases the lock; that is what `SetPool` does when it
  ## retires a chain. Must be called while the handle is still mapped, i.e.
  ## before `finish`.
  h.s.markChainRetired()

proc finish*[K](h: var SetHostT[K]) =
  ## End the host lifecycle: announce the consumer is gone (so any late producer
  ## `emit` fast-fails with `emConsumerGone`), then unmap. Take the evidence
  ## with `collectFinal` BEFORE this, not with `items`. Terminal for THIS
  ## handle — but no longer terminal for the CHAIN: `reset` re-arms the liveness
  ## token, so a chain that was marked gone can still be recycled (as long as
  ## it is still mapped, i.e. `markConsumerGone` was used rather than `finish`).
  h.s.markConsumerGone()
  h.s.detach()

proc attachProducer*(path0: string; maxElementBytes = 0): SetProducer =
  ## Default-policy attachment; its lifecycle and copy semantics are unchanged.
  attachProducerT(path0, IdentityKey, maxElementBytes)

proc startHost*(dir, runId: string; appId = "io-mon"; shard0Cap = 1024;
    shard0ArenaCap = 256 * 1024; chainBudgetBytes = 0'u64): SetHost =
  ## Default-policy host, also used by the unchanged default pool.
  startHostT(dir, runId, IdentityKey, appId, shard0Cap, shard0ArenaCap,
    chainBudgetBytes)

type
  PolicyWordReadStatus* = enum
    pwrRead, pwrUnavailable, pwrInvalidWord
  PolicyWordRead* = object
    status*: PolicyWordReadStatus
    generation*: uint64
    value*: uint64

proc readPolicyWord*[K](h: var SetHostT[K]; word: int): PolicyWordRead =
  ## Checked acquire read. Serialize host reset/finalization with this read,
  ## just as with snapshot. A zero value is not an attachment failure.
  mixin extraControlWords
  if word < 0 or word >= extraControlWords(K):
    return PolicyWordRead(status: pwrInvalidWord)
  if not h.s.available:
    return PolicyWordRead(status: pwrUnavailable)
  result.status = pwrRead
  result.generation = h.s.generation
  result.value = h.s.controlWord(word)

proc readPolicyWord*[K](p: var SetProducerT[K]; word: int): PolicyWordRead =
  ## The producer's counterpart of the host's checked acquire read: extra
  ## control word `word` of the control block in the shard0 this producer
  ## attached, read through its own mapping. A consumer that publishes a
  ## value to its producers (one written before any producer exists) needs
  ## each producer to read it from the chain the producer is registered
  ## against; a second attachment of the same path could reach a different
  ## file if the path were retargeted in between. Read-only: the producer
  ## handle exposes no write to policy words (other attachments can still
  ## write them, so a consumer must not treat a word producers could have
  ## changed as trusted). Do not call it concurrently with `emit` on the same
  ## handle: growth may reallocate the handle's shard list (`shards`).
  mixin extraControlWords
  if word < 0 or word >= extraControlWords(K):
    return PolicyWordRead(status: pwrInvalidWord)
  if not p.s.available:
    return PolicyWordRead(status: pwrUnavailable)
  result.status = pwrRead
  result.generation = p.s.generation
  result.value = p.s.controlWord(word)
