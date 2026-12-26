# nim-shm-gset

A shared-memory, lock-free, **grow-only set (G-Set)** for Nim — the transport
that [io-mon](https://github.com/metacraft-labs/io-mon) uses to capture a
monitored process tree's file dependencies without losing events. Sibling to
[`nim-shm-queue`](../nim-shm-queue); domain-free (the element is an opaque byte
blob — the consumer supplies the encoding).

## What it is

A **state-based (convergent) CRDT**: a bounded join-semilattice whose merge is
**set union**. Insert is idempotent, nothing is ever deleted, merge is
order-independent — which is exactly why the shard-and-merge model is correct
regardless of write order, writer, or duplication.

- **Pure membership.** The only shared-memory mutation of the set itself is
  an idempotent *slot-claim* (CAS an empty slot to an element-record offset).
  There is **no per-element mutable value**, so the lost-update race class does
  not exist. The bookkeeping around a claim is counters in shard0's header (the
  arena bump pointer, the occupancy and loss counters, and the count of inserts
  in flight that the final union drains), each changed by an atomic
  read-modify-write.
- **Dedup at the source.** Re-observing an element is a probe that finds it
  present and returns without writing anything: no CAS and no counter, so
  duplicates do not contend. Only a NEW element pays for its claim: the arena
  reserve and the slot CAS, and two sequentially-consistent CAS on the in-flight
  count, one header word every producer of the chain shares. The table is
  bounded by *distinct* elements, not *events*. A probe storm (the same path
  stat'd thousands of times) collapses, so backpressure never arises — no
  producer ever blocks, and the consumer never drains a queue (its one wait is
  `collectFinal`'s, for inserts already in flight).
- **Lock-free open-addressed hash table**, linear-probe on collision.
- **File-backed** (one file per shard, `mmap(MAP_SHARED)`): "persists" == "the
  file exists", decoupled from mapping count, surviving producer death and
  `exec` (see "Cross-OS lifetime" under "Design background").
- **Position-independent**: the only things in shared memory are **offsets**
  (a slot holds the byte offset of its record within the same shard) and
  **counts** (the chain length). No absolute pointer lives in the segment, so it
  maps correctly at a different virtual base in every process.
- **Growth by sharding, not migration**: when the newest shard crosses a load
  threshold, a producer links a new, larger shard file onto the chain
  (exclusive `link`, so a double-grow never leaks a shard file); inserts
  continue there. The control block (chain count, consumer liveness,
  growth-failure counter) lives in the first shard. Publish-before-write: a
  shard is fully initialised and linked under its final name before the chain
  count is bumped, and the reader also directory-scans, so a crash never strands
  discoverable data.
- **Intern arena**: an append-only bump allocator holds the variable-length
  element bytes; the slot references its record by offset (no hot-path heap
  allocation on insert). A record is reserved before its slot is claimed, so
  arena use is the distinct elements plus the records of inserts that lost the
  slot race to an equal element or died between reserve and publish. Those
  records are unreachable and are reclaimed by the next reset (later, when an
  insert was still running across that reset: "An insert that spans a reset");
  an arena that runs out grows the chain like a full table does, and a chain
  that cannot grow reports saturation.
- **Single-threaded final merge**: the reader unions all shards into the
  authoritative distinct set. The final union is taken by `collectFinal`
  (see "The final union" below), which first closes admission and waits for
  inserts in flight; `items` / `snapshot` read a set that may still be growing.
- **Reaper** (`reapStaleSegments(dir, appId)`): cross-restart GC of shard files
  whose owner is gone (boot-id + owner-pid staleness, `flock`-guarded against a
  starting run). SCOPED to one `appId`: anchors are named
  `{appId}~{chainSeq}.{boot}.{pid}.shardN`, and the reaper only considers its own
  app's anchors, so one application never reaps another's segments even when
  they share a directory (the reserved `~` keeps the appId unambiguous). The
  name carries only what SCOPING and STALENESS need — `chainSeq` is an opaque
  per-owner uniquifier, not an identity. The run IDENTITY is a **header** field
  (`reapStaleSegmentsDetailed` reports it per collected chain, `runId` reads it
  off an attached chain), so a recycled chain is re-stamped in place and can
  never carry a stale name-borne `runId`.
- **One principal per chain.** Every process that maps a chain runs as the user
  that created it: a shard file is created owner-only, with mode `0600` passed
  to `open` on POSIX and a protected owner-only DACL passed to `CreateFileW` on
  Windows. Any mapper can write every word of a chain, so the CAS protocol
  orders cooperating processes and authorises nothing; a chain, and a
  `SetPool` that recycles it, serves one user's work only.
- **Deterministic schedule hooks** (`-d:shmGSetScheduleHooks`): test-only seams
  at every CAS/publish site so interleavings can be driven deterministically.
- **Linux, macOS and Windows**, natively. Nothing about the algorithm was ever
  POSIX-specific — it is offsets, C11 atomics and one shared file mapping — so
  the whole platform difference lives in `shm_gset/platform`, which spells a
  dozen syscalls once per OS (`mmap`/`MapViewOfFileEx`, `unlink`/`DeleteFileW`,
  `flock`/`LockFileEx`, `kill(pid, 0)`/`OpenProcess`, and so on).

  The durability contract, **"persists == the file exists"**, is met
  IDENTICALLY on Win32 rather than weakened to fit it. The common belief that
  Windows forbids deleting or renaming a mapped file is a property of the SHARE
  MODE, not of the mapping: every open here passes `FILE_SHARE_DELETE`, and a
  view then stays fully readable and writable after its name is gone, exactly
  as on POSIX. `tests/test_shm_gset_platform.nim` measures that on both
  platforms, including the reaper's own sequence (unlink while a descriptor is
  still open), which is the case that makes the share mode load-bearing — drop
  `FILE_SHARE_DELETE` and only that case fails. The one restriction Win32 really
  does impose is SHRINKING a mapped file, which growth-by-sharding never does:
  a shard is sized once, on a fresh temp file, before it is ever mapped.

  If you drive `shm_gset/pool` from several host threads on Windows, read the
  shutdown-order contract on `SetPool` first — it is a real constraint, not a
  style note.
- **Portable no-op arm**: still compiles everywhere else; `shmGSetSupported ==
  false` on any platform the shim does not cover, where every op reports
  unavailable.

## Design background

The code, the tests and the verification artifacts refer back to the concepts
below by these headings. Each is explained here so that the reference resolves
inside this repository.

### Requirement labels (LF-1, LF-2, LF-4, LF-5)

The set exists to carry a dependency capture **without loss**. Four short
labels name the requirements it is held to; each is asserted by a test:

- **LF-1 — loss-freedom.** Every element a producer hands to the set either
  reaches the consumer's final union or is accounted for by an explicit,
  counted signal (the growth-failure counter, `emOversize`, `emSaturated`),
  which the consumer turns into an "incomplete capture" verdict. No silent drop.
- **LF-2 — no orphan producer, fail fast.** A producer that has no attached
  consumer does not quietly write somewhere nobody reads; it reports
  `emUnavailable` and its caller treats the capture as incomplete. The
  transport interface (below) owns the host lifecycle so that a well-formed
  host cannot end up with producers and no consumer.
- **LF-4 — no hang against a dead consumer.** A producer is never blocked
  waiting on a consumer. For this set the property is structural: insert has no
  wait in it. A consumer that marked itself gone makes `emit` fail fast with
  `emConsumerGone`.
- **LF-5 — oversize is not loss.** An element larger than a shard's arena is
  still captured, because the chain grows to fit it. An allocation that is
  genuinely impossible surfaces as signalled saturation, and a producer
  configured with a hard per-element cap reports `emOversize`. Neither is a
  silent drop.

### The orphaned-descendant incident

Several comments call a particular process shape "the orphaned-descendant
incident". It is the case that motivates this library's fail-fast and
quiescence rules: a long-lived process started inside a monitored process tree
(a daemon, say) **outlived the monitored root**. The root exited, its host
stopped consuming and cleaned up — but the descendant kept running and kept
producing records into a file that no consumer would ever read again, until
that file filled the disk.

Two consequences follow, and the code is written around both:

- "the monitored tree has exited" is **not** evidence that every producer is
  gone, so `reset` checks for live attached producers instead of assuming it
  (see "The quiescence precondition is the crux"), and the pool bounds how
  long it retries a chain such a descendant keeps busy;
- a producer with no consumer must fail fast rather than accumulate (LF-2,
  LF-4 above).

### Growth by sharding

The set never migrates a live table. When the newest shard reaches a load
factor of 0.5 (or its arena is exhausted), a producer creates a new shard file
`GrowthFactor` (4) times larger, initialises it fully, links it under its final
name with an exclusive `link` — so of two concurrent growers exactly one wins
and the other's file is abandoned and cleaned up, never leaked — and only then
bumps the chain count ("publish-before-write"). Producers that have not yet
noticed the new shard keep inserting into older ones; that is harmless because
nothing is ever copied out of a shard and the reader unions every shard. The
low load factor keeps probe runs short and guarantees the union reader room.
Shard0, the well-known first shard, carries the control block and is never
replaced, only appended past.

### Cross-OS lifetime

Shards are **regular files**, mapped with `mmap(MAP_SHARED)` on POSIX and with
`CreateFileMapping` over a real file handle on Windows, rather than anonymous
or named shared memory. The reason is that named shared-memory lifetime differs
by OS: a POSIX `shm_open` object persists until it is unlinked, but a Windows
page-file-backed section is destroyed when its last handle closes, so if every
producer died before the consumer mapped it the data would be gone. With
file-backing, "the data persists" means "the file exists" on every OS —
independent of how many processes have it mapped, surviving producer death and
`exec`. It also sidesteps macOS's short `shm_open` name limit and Windows'
section-namespace privileges. A tmpfs directory (`/dev/shm`) avoids writeback
on Linux.

### The single-threaded union reader

Only one reader — the consumer — computes the result. It walks the whole chain
and unions every shard into one ordinary, sequential table: no CAS and no
atomics, so it can pack densely. Because merge is set union, duplicates across
shards, elements written into an older shard after a newer one was linked, and
a partially filled last shard all fold cleanly, and order is irrelevant. This
union is the source of truth for the capture. "The final union" (under "API
sketch") gives the admission-closing protocol that makes it final.

### The reaper

`reapStaleSegments(dir, appId)` is the cross-restart garbage collector for
shard files left behind when the consumer itself crashed. A chain is stale when
it was created on a different boot (the boot id in its name differs: after a
reboot pids mean nothing) or when its owner pid is dead on the current boot.
Chains whose owner is alive are left alone, and an `flock` on shard0 protects a
run that is just starting. The reaper is scoped to one `appId`, as described in
the "What it is" list.

### The transport interface

`shm_gset/transport` is a transport-agnostic producer/consumer surface, so that
a capture host can swap this set for another lossless transport (such as the
ring in `nim-shm-queue`) as a configuration choice rather than a rewrite:

- the **host** calls `startHost` (creates the chain and registers consumer
  liveness), hands the host's `path0` to producers, reads the union, and calls
  `finish` (mark the consumer gone, detach);
- a **producer** calls `attachProducer(path0)`, then `emit(blob)`, which
  returns exactly one `EmitStatus` — `emInserted`, `emExists`,
  `emConsumerGone`, `emOversize`, `emSaturated` or `emUnavailable` — and never
  a "spilled to a file" outcome.

Owning the lifecycle in the interface is what closes the LF-2 gap of a
hand-rolled host that forgets to register its consumer.

### Header layout revisions

The shard header layout has four revisions, recorded in the magic word
(`shardLayoutRevision`):

- **revision 1** — the run identity is part of the shard file NAME, with a
  128-byte header;
- **revision 2** — the run identity moved into a 256-byte header ("`runId` is
  out of the filename"), so the name carries only scoping and staleness;
- **revision 3** — every slot entry is generation-stamped, which is what makes
  `reset` O(1) ("Reset and recycling");
- **revision 4** — the final union ("The final union"): the consumer-liveness
  token holds the generation it admits instead of 1, and the header gained the
  count of inserts in flight, the stale in-flight count and the count of
  refused inserts, in words that were reserved. Sizes and offsets are otherwise
  unchanged.

A producer and a host built from different revisions refuse each other
(`afLayoutSkew`) instead of misreading the header: a revision-3 producer would
take any nonzero token for "alive" and would neither count its writes in flight
nor be refused after the close. **Rebuild both** when the revision moves; a
deployment that rebuilds only one side sees every attach refused as a layout
skew ("Version skew is diagnosable").

The recycling pool (`shm_gset/pool`) is built on revision 3 and does not
change the layout.

## The key discipline is a parameter

The structure separates three projections of an element that used to be the same
thing, and makes them a compile-time parameter `K` of `ShmGSetT[K]`:

| projection | hook | what it is |
|---|---|---|
| the bytes **stored** | — | the whole blob, memcpy'd into the arena |
| the bytes **hashed** | `primaryKeySpan` + `hashKey` | the PRIMARY KEY. All elements sharing one occupy a single contiguous probe run, so `withPrimaryKey` enumerates them with no stored chain and no pointer update |
| the thing **compared** | `identityFp` + `identityEq` | element IDENTITY: a 64-bit fast-reject fingerprint in the arena record plus the authoritative comparison |

`K` is a phantom type carrying nothing at runtime; the hooks are overloads on
`typedesc[K]`, resolved and inlined at instantiation — no vtable, no indirect
call, no heap, and nothing added to shared memory. A policy may additionally
enlarge the per-chain control block (`extraControlWords`, e.g. for a generation
counter that orders tombstones).

The hooks of one policy must agree, and nothing checks that at run time:

- `identityEq` is an equivalence under which equal elements are interchangeable
  (the slot-claim keeps whichever it saw first).
- Two elements `identityEq` calls equal have equal `identityFp` and equal
  primary-key bytes, so they share one probe run and the fingerprint never
  rejects an equal element before the authoritative comparison.
- `primaryKeySpan`, `hashKey` and `identityFp` are pure functions of the
  element's bytes, with no per-process seed: every process that maps a chain
  places and fingerprints an element identically.
- A policy that changes any hook, or `extraControlWords`, overrides
  `keyFormatVersion`, so a chain is never attached under a different discipline.

`ShmGSet = ShmGSetT[IdentityKey]` makes all three projections the identity, which
is io-mon's discipline: same API, same probe behaviour, and **byte-identical
shard files** (asserted against golden digests in `tests/test_shm_gset_keyed.nim`).

```nim
# a multimap keyed on a field of the element
type MyKey = object
proc primaryKeySpan*(_: typedesc[MyKey]; blob: openArray[byte]): tuple[a, b: int] =
  (20, 51)                                    # hash THIS sub-range only
proc keyFormatVersion*(_: typedesc[MyKey]): uint32 = 2
proc extraControlWords*(_: typedesc[MyKey]): int = 1   # e.g. a generation counter

var s = createSetT(dir, "app", "run", MyKey)
discard s.insert(element)                     # placed by primary key
for v in s.withPrimaryKey(keyBytes):          # the probe run IS the enumeration
  use(v.bytes)                                # zero-copy view, no allocation
```

## API sketch

```nim
import shm_gset/transport

# CONSUMER (host): create shard0, register liveness, get the well-known path.
var h = startHost(dir, runId)          # shard0Cap / shard0ArenaCap optional
setEnv("REPRO_MONITOR_DEP_SHM", h.path0)

# PRODUCER: attach by shard0 path; emit is idempotent + lossless, and refused
# (emConsumerGone, counted) once the host has closed admission.
var p = attachProducer(path0)
# emInserted | emExists | emSaturated | emConsumerGone | emOversize | emUnavailable
discard p.emit(elementBytes)
# From a signal handler, or with no file descriptor left: shard0 only, never
# grows. A full shard0 bumps the growth-failure counter instead (emSaturated),
# so the element's absence is still signalled.
discard p.emitNoGrow(lossElementBytes)

# CONSUMER: the final union (source of truth for the depfile), taken after
# admission is closed and inserts in flight have drained ("The final union").
let final = h.collectFinal(drainBound)
for element in final.elements: ...
if not final.complete: ...              # still draining, or an emit refused ⇒ mcIncomplete
echo h.shardCount(), h.growthFailures()  # metrics; growthFailures>0 ⇒ mcIncomplete
h.finish()                              # mark the consumer gone, then unmap
# shardCount is the directory view. Inserts go to the core set's
# insertShardIndex(), which can be one lower; a flattener bounds its range by
# that, not by shardCount.
```

The core set (`import shm_gset`: `createSet`, `attachSet`, `insert`,
`insertNoGrow`) is the same chain with the same refusal: after the close its
inserts return `isUnavailable` (see "The final union"). Producers use `emit`
and `emitNoGrow` for what the transport adds: one `EmitStatus` that tells a
gone consumer (`emConsumerGone`) from a full chain, and the per-element size
cap (`emOversize`). Attaching registers a producer either way.

### The final union

A walk of `items` while a producer is still attached can pass a slot that the
producer then fills: its insert returns `isInserted`, and the element is in
neither the walk nor any loss counter. So the union that is evidence is taken
by one operation, `collectFinal(bound)`, in three steps:

1. **Close admission.** Mark the consumer gone, so that every insert that
   starts afterwards fails instead of succeeding: `emit` and `emitNoGrow`
   with `emConsumerGone`, and the core `insert`, `insertNoGrow`,
   `insertIfConsumerAlive` and `insertNoGrowIfConsumerAlive` with
   `isUnavailable`.
2. **Drain.** Wait, up to `bound`, until no insert that started before the
   close is still in flight: the producer registry shows no live producer and
   the chain's count of inserts in flight, which every insert that writes
   raises before its reserve and lowers after its publish or failure (a
   duplicate writes nothing and is not counted), is zero.
3. **Union.** Walk every shard once and return the elements, with
   `complete = true`.

If the drain does not finish within `bound` (a producer that is still alive,
or one the registry does not track), step 3 still runs and returns
`complete = false`: the caller reports the evidence as incomplete
(`mcIncomplete`), never as final. An insert refused before the union is
taken does the same, because its element may be missing from the union. An
insert that returned `emInserted` or `isInserted` is therefore in a complete
result, and an incomplete result says so.

The refusal rule is conservative. An insert refused before it looks for its
element is counted too, so a refused duplicate, an element the union already
holds, also makes the union incomplete. The rule can only under-claim
(report a whole union as incomplete), never over-claim (report a union as
complete when an element is missing).

**Every insert form is refused after the close.** Each one, the core `insert` and
`insertNoGrow` included, raises the in-flight count and then reads the
liveness token, both sequentially consistent, while `collectFinal` stores
"gone" and then reads the count, so one of the two sees the other. A producer
the registry does not show (a forked child inserting through the handle it
inherited) is refused like any other once admission is closed. The cost is one
acquire load per insert, before the probe, and one sequentially consistent
load per write step, after the raise: a plain load on x86-64, `ldar` on
AArch64 (the standard C11 mappings,
<https://www.cl.cam.ac.uk/~pes20/cpp/cpp0xmappings.html>).

## Reset and recycling

**A pool keeps only chains that did not grow.** `newSetPool(...,
maxIdleShards = 1)` is the default: a chain released with more shards than that
is retired (`rrGrown` in `stats.retired`) instead of being kept idle, because
reset keeps a chain's shards and a pool that kept a runaway action's grown chain
warm would hold it resident for the life of the process. What a pool amortises
is creating shard0. `maxIdleShards = 0` keeps every chain regardless of size.
`newSetPool(..., chainBudgetBytes = N)` gives each chain it creates that byte
budget.

### Typed transport and prepared generation publication

`SetHostT[K]` and `SetProducerT[K]` carry a custom key policy through the
transport lifecycle. Create with `startHostT(dir, runId, K)`, attach with
`attachProducerT(path0, K)`, and use the existing read/emit/reset/finish methods.
`SetHost` and `SetProducer` remain aliases for `IdentityKey`; the default pool
and default shard bytes are unchanged. `readPolicyWord(index)` on a typed host
returns a checked status plus the acquire-read generation and word. A typed
producer has the same read-only `readPolicyWord(index)`, through its own
mapping of the shard0 it attached, so a value the consumer published before any
producer attached is read from the chain the producer is registered against.
Do not call it concurrently with `emit` on the same handle. Serialize
host reset/finalization with reads, as with snapshots.

Copies of ordinary handles share the mapping lifetime and do not create
independent producer registrations. After one copy detaches, other aliases
must not be used or detached. Use a separate attachment for an independent
lifetime; the publisher owner below creates one internally.

For a policy that reserves a control word, `shm_gset/generation_publisher`
provides a separate, move-only owner:

```nim
var storage: PreparedGenerationPublisher # zero-initialized, stable address
var publisher = openGenerationPublisher(host.path0, MyPolicy, 0, storage)
if publisher.available:
  let status = publishPreparedGeneration(addr storage)
  # gpsPublished / gpsAlreadyPublished record the captured generation.
publisher.close()
```

The owner privately attaches and registers against the same existing anchor;
it borrows nothing from an ordinary producer and exposes no insertion or raw
mapping. Moving the owner preserves its binding. Copying is a compile error.
Closing it disarms storage before deregistering and unmapping; repeat close is
safe, and the same storage can then be bound again. A second live or racing
binding is refused without disturbing the first owner. Partial preparation
failure releases its attachment and storage claim.

Storage must outlive the owner and stay at the same address until close
completes. Never copy or reinitialize live storage. C consumers use
`generation_publisher.h` and `SHM_GSET_GENERATION_PUBLISHER_INIT` (or static
zero initialization). Open/close/destruction require publication quiescence;
this is not a concurrent-unmap protocol. Publication itself is concurrent and
reentrant, uses only lock-free atomic operations in the library's C unit, and
does not call Nim, access TLS/errno, allocate, perform I/O or resolve symbols.
Unsupported atomic targets refuse preparation.

Publication returns distinct unavailable, consumer-gone, stale-generation and
invalid-state outcomes. A success records the captured generation as observed
by the final acquire, not a guarantee against reset after return. Production
registration prevents reset while the owning process remains attached. Even a
delayed old-generation CAS cannot erase a newer mark or turn an old mark into
a current one. Reset never clears policy words: the consumer interprets a
word equal to its generation as marked, a smaller word as historical, and a
greater word as invalid metadata. Generation exhaustion still refuses reset.

After a private-address-space fork, a recycling consumer must close the
inherited owner and reopen before the child publishes. Child close preserves
the parent's registration. Inheritance alone does not register the child's PID
and cannot prevent reset once the original producer dies.

**Status: IMPLEMENTED (`reset` + the host-side pool, `shm_gset/pool`).**
Motivated by hosting the file-access monitor inside a long-lived build daemon
rather than in one process per action: a long-lived daemon that owns the set
can hand an already-grown chain to the next action instead of creating and
growing a fresh one, so grow-only becomes an amortisation rather than a
per-action cost. A per-action monitor process cannot
do this — it dies with its segment.

The library offers this directly: **one reset operation that recycles the OS
shared memory into a fresh, empty gset**, so callers never open-code it.

```nim
proc reset*(h: var SetHost; runId: string): ResetStatus
  ## Recycle this chain into a FRESH empty set, reusing the mapped shards.
  ## Consumer-only. Requires quiescence (see below).
```

The status is RETURNED, not a `void` with a documented precondition: the
operation's defining property is that it can REFUSE (`rsBusyProducers`,
`rsProducersUntracked`, `rsGenerationExhausted`, `rsNotConsumer`,
`rsInvalidRunId`, `rsUnavailable`), and a refusal the caller cannot see is a
precondition nobody enforces one call frame later. It is not `discardable`
either.

### Generation-stamped, so reset is O(1)

The naive reset — zero the slot tables and the intern arena — costs
O(*capacity*): what the chain **grew to**, not what the next action uses, so a
small action recycling a large chain pays for the whole thing.

Instead, each slot entry is generation-STAMPED: it packs
`(generation shl 32) or offset`, and a slot is empty unless its stamp equals the
chain's current generation. Reset is then a **single store, O(1) at any chain
size** — measured flat at ~2 µs whether the chain has one shard or six (1.9 vs
2.0 µs on an idle machine, 2.24 vs 2.23 µs on a loaded one: the absolute number
moves, the two do not diverge) and
asserted structurally by `reset_is_constant_time`, which shows reset writes
nothing outside shard0's fixed header.

The generation lives IN the entry rather than beside it so the claim stays a
single-word CAS; a (generation, offset) pair in two words could not be claimed
atomically, and a claim that is not atomic is a torn slot. The per-shard arena
bump pointer, occupancy counter and growth-failure counter are stamped the same
way, so each **rebases itself** on first use in a new generation and reset does
not have to walk the chain to reclaim them either. Stale bytes stay resident but
are unreachable through the set, because no slot referencing them matches the
current generation; a process that maps the shard can still read them, which is
why a chain is recycled only within one principal (see *One principal per
chain*).

Two bounds follow from the packing and are ENFORCED rather than assumed:
a shard file may not reach `MaxShardBytes` (4 GiB — growth past it is a
SIGNALLED saturation, never a truncated offset), and a chain may not be recycled
more than `MaxGeneration` (2^32-1) times. On reaching the last generation
`reset` returns `rsGenerationExhausted` and the caller creates a new chain.
Wrapping would make a slot written 4.29e9 recycles ago read as live under the
reused stamp, and the alternative — scrubbing every slot on wrap — is both
O(capacity) and NOT crash-atomic, since it destroys the old contents before the
commit point.

**A chain byte budget is optional and chosen by the owner.**
`createSet(..., chainBudgetBytes = N)` (and `startHost(..., chainBudgetBytes =
N)`) stores `N` in shard0's header, at a word that older builds left reserved
and zero, so a chain written by an older build reads "no budget". Whichever
process grows the chain, owner or producer, refuses a new shard that would take
the total size of the chain's shard files past `N`, and that refusal is the same
SIGNALLED saturation as the per-shard cap: `isSaturated` from `insert`, and
`growthFailures() > 0`. `chainBudgetBytes()` reads it back; 0 means no budget,
the default. Without a budget a chain is bounded only by the per-shard cap and
growth geometry, which at a consumer's default sizes is a figure nobody chose.

The generation is a field of the FIXED header, not a policy-owned
`extraControlWords` entry. The first design assumed the latter (the doc comment
on `extraControlWords` advertises "a global generation counter"), but it is the
wrong hook here for two reasons: the extra control words are the POLICY's, and
the keyed action-cache discipline already uses word 0 for its own tombstone
generation, which the library would have had to steal; and reserving one for
every discipline would shift the slot array for all of them a second time. The
chain generation is a library-level concept that every key discipline needs, so
it belongs in the header.

This is also what makes recycling *correct* rather than merely cheap: entries
from the previous action cannot be read back through the set, so one action's
dependencies can never be attributed to another.

### The quiescence precondition is the crux

Reset is sound only when **no producer of the finished action can still
insert**. A producer still attached when the generation flips reads the new
generation at its next insert, and its element is attributed to the *next*
action — a wrong dependency set, the cardinal sin this library exists to
prevent. (An insert already *running* when the generation flips read the old
generation. It is kept out of the new set without waiting for it: "An insert
that spans a reset" below.)

The natural quiescence point is "the monitored process tree has fully exited".
**That must be checked, not assumed.** The orphaned-descendant incident (see
"Design background") is precisely a descendant that outlived its root and kept
producing — the same class that makes reset dangerous. So `reset` verifies no
live attached producers remain and **refuses** otherwise, rather than trusting
the caller's lifecycle.

The evidence lives in the chain: shard0 carries a **producer registry**
(`MaxRegisteredProducers` pid entries). `attachSet` claims one and `detach`
releases it; `reset` refuses while any registered pid is still alive
(`attachedProducers` exposes the same predicate). A producer that dies without
detaching leaves a dead pid, which is reclaimed by whoever next scans, so a
crash does not make a chain permanently unrecyclable; pid REUSE can only make
the scan see a live pid that is not really a producer, i.e. cause a spurious
refusal, which is the conservative direction. A release only ever clears the
CALLING process's own entry, which is what makes it fork-safe: io-mon's shim
detaches the inherited handle in a fork CHILD and re-attaches under the child's
own pid, and an unconditional clear there would deregister a parent that is
still alive and producing. A producer that finds the registry
full still attaches — never fail a producer for a bookkeeping reason — but
counts itself in an overflow word, and `reset` refuses while that is nonzero,
reporting `rsProducersUntracked` rather than `rsBusyProducers`. The distinction
matters: a busy chain becomes recyclable again when those processes exit, but an
UNTRACKED producer that dies without detaching leaves a count that never falls,
so a pool must retire that chain instead of retrying it. Reporting both the same
way would let a chain quietly stop recycling forever.

Checking is not enough on its own, and this is the part the TLA+ model caught:
a producer can attach in the window BETWEEN the check and the commit, and then
insert under the new generation. So the check is bracketed by a **seal**. Reset
stores the seal and then scans the registry; an attaching producer claims its
registry entry and then reads the seal, backing out if it is set. That is a
store-buffer (Dekker) shape, and "neither side sees the other" is permitted by
release/acquire AND by x86-TSO — so those four accesses are sequentially
consistent, as are the four of the admission handshake behind the final union,
the library's other store-buffer pair. Removing the seal from the model violates the
no-cross-generation-leakage invariant; downgrading it to release/acquire in the
C11 core reproduces the leak on real x86-64 hardware.

**This is the case for the formal tier (obligation (a) under "Verification
obligations"), and it is worth stating plainly.** The
quiescence check passes every functional test that can be written for it: the
chain really is quiescent when it is checked, every producer really has exited,
and a test can only observe the states the implementation lets it reach. The
model found the hole because it explores the interleaving where a producer
attaches AFTER the check and BEFORE the commit — a window a few instructions
wide that no functional test would ever have hit, and whose consequence is not a
crash but a silently wrong dependency set. The seal, the first `seq_cst` pair
in the library (the second closes admission for the final union), exists
because of a TLC counterexample, not because of a red test.

### Ordering and the atomic commit point

The generation bump is the commit. Everything else must be ordered **before** it
becomes visible:

- **Re-arm the consumer-liveness token.** `markConsumerGone` used to be
  terminal; a recycled chain whose token is still "gone" makes every producer on
  the next action fast-fail with `emConsumerGone` — monitored by nobody,
  silently. Reset re-arms it with the new generation and only then publishes
  the generation, and `consumerAlive` acquire-loads the GENERATION first and
  the token second, so observing the new generation implies observing the
  re-armed token. (The transport now also exposes `markConsumerGone` on its
  own, so an action can be ended without tearing the chain down.)
- **Crash mid-reset must leave the chain fully-old or fully-new**, never half.
  A single release-store of the generation gives that — including for the
  IDENTITY, which is why there are **two runId slots** selected by
  `generation and 1`. Reset stamps the slot the NEXT generation will select,
  never the one currently being read, so a crash before the commit leaves the
  old identity on the old contents. A single in-place field could not: the
  window between rewriting it and bumping the generation is a chain whose
  finished action's contents carry the next action's identity.
- **Wraparound** is refused rather than risked — see above.

### An insert that spans a reset

`reset` refuses while a registered producer is alive, but it does not wait for
inserts in flight: a producer that died in flight would hold every later reset,
and an insert through a handle the registry does not show (a fork child's
inherited copy after its owner detached) is not in the registry anyway. Such
an insert read the old generation, and it is stopped where it meets the new
one:

- the liveness token holds the generation it admits (0 once closed), so an
  insert that read the old generation is refused (`emConsumerGone` or
  `isUnavailable`; counted under the old generation while the counter words
  still carry it) once the token has been re-armed for the new one;
- an insert that finds the count of inserts in flight, the arena's bump
  pointer or a slot already stamped with a newer generation writes nothing and
  returns `isUnavailable` (`emConsumerGone` for an emit);
- an insert that reserved its arena bytes under the old generation may still
  write them after the commit, so the new generation does not rebase an arena
  while such an insert may be running: its records go above every byte an
  older insert holds. The older inserts' count moves to a stale in-flight word
  when the new generation first raises the count, and the arena is rebased
  again by the first reserve after they have all finished. A producer that
  dies in that window never finishes, so the chain stops reclaiming arena
  space and grows instead; the pool retires a grown chain on release
  (`maxIdleShards`).

What such an insert published under the old generation reads as empty under
the new one, and a newer generation takes back any slot it claimed, so the
next action's union and its lookups never see it.

### The host-side pool — **landed** (`shm_gset/pool`)

`reset` makes recycling possible; `SetPool` makes it happen. A long-lived host
asks the pool for a chain per action and gives it back when the action ends:

```nim
import shm_gset/pool

var pool = newSetPool(dir, appId = "io-mon")     # once, per host process
var lease = pool.acquire(runId)                  # per action
setEnv("REPRO_MONITOR_DEP_SHM", lease.path0)
...
let evidence = lease.collectFinal(drainBound)    # the action's evidence
lease.release()                                  # the action ENDS here
doAssert pool.close() == 0                       # at shutdown; 0 == nothing left
destroySetPool(pool)                             # ...and free the pool itself
```

**Release every lease, and check what `close` returns.** `close`'s result is the
number of leases that never came back, and it is the caller's only signal: on a
nonzero result *the shard files of those chains are still on disk when `close`
returns*. It deliberately does not unlink them, because from the pool's side a
lease an action is still writing to and a lease that was dropped and never will
come back are the same state, and unlinking the live one is the "reap a live
segment" fault the owner-pid rule exists to prevent. Those files are swept by
`destroySetPool`, which is the host's statement that no thread will touch the
pool again — so a host that never calls it, and drops leases, keeps them for the
life of the process. `destroySetPool` also frees the pool object itself; it is a
separate step from `close` so that a closed pool stays safely callable (`acquire`
returns `prClosed`) while another thread is still shutting down.

Measured: twelve actions of the same size through one pool link **4** shard
files; the same twelve without it link **48** (`pool_stops_growing_after_warmup`
asserts both, in the same run, so the saving is a measurement and not a claim).

**The pool owns reset, structurally.** A `SetLease` has no public constructor,
exposes only the action's read surface plus `collectFinal`, which closes
admission for that action and drains it (no `reset`, no `finish`, no
`markConsumerGone`), and cannot be copied (`=copy` is an error, so a lease
released twice is a compile error rather than two actions sharing one chain).
`acquire` cuts a lease from an idle chain only when `reset` returned `rsReset`,
double-checked against the chain's own published generation having advanced past
the value the pool was holding. That second check is *defence-in-depth, not the
guarantee*: `reset` publishes the generation bump as its commit store before it
can return `rsReset`, so `rsReset` already implies it, and deleting the check
reddens no test. What it buys is that the hand-out condition is stated over the
segment's published state rather than over a return value alone. The only other
path to a lease creates a chain, which is empty by construction. And while a
chain is leased the pool holds no handle to it at all — `acquire` MOVES the
`SetHost` out of the idle list — so two leases over one chain is not a race to
be won but a state that cannot be represented.

Reset happens on ACQUIRE, not on release, because reset stamps the run identity
and the next action's identity is not known until then. Release marks the
consumer gone (so a late producer of the finished action fast-fails with
`emConsumerGone` instead of writing into the chain the next action is about to
be given); acquire's reset re-arms it. That is asserted against a real producer
still attached across the boundary, in
`release_marks_the_consumer_gone_for_a_late_producer`: its next `emit` after the
release returns `emConsumerGone`, and it links no new shard file.

That check at the start of an `emit` does not fence an insert already past it,
and such an insert may be about to grow the chain. **Linking a shard and retiring
a chain are serialized**: both take one per-chain exclusion that a process's death
releases, and a producer links a shard only after re-reading, inside that
exclusion, that the chain is not retired. Retirement marks the chain retired and
then unlinks inside the same exclusion. So a shard is either linked before
retirement's unlink, which then removes it, or not linked at all; a producer
that dies mid-growth leaves either no new file or a linked one that retirement
removes. This is what makes retirement's unlink safe under an attached producer.
The exclusion is an advisory lock (`flock`, `LockFileEx` on Win32) on a
descriptor of shard0, and the mark is a flag in shard0's header. Both orders are
asserted with a real producer thread held by the schedule hook across a
retiring release: parked before the lock, it links nothing (`a producer that is
growing the chain when it is retired leaves no shard`); parked inside it, the
release waits and then removes the new shard (`retirement waits for a producer
that is linking a shard, then removes it`).

**`SetPool` is a `ptr`, not a `ref`, and that is load-bearing.** ORC's reference
counts are atomic only under `-d:gcAtomicArc`, so handing a `ref` to N host
threads races the counter and frees a live object — which surfaces as a SIGSEGV
inside the Nim runtime, far from the code responsible. The first version of this
pool was a `ref object`; it passed every functional assertion and then crashed
intermittently — a minority of whole-file runs, at a sampled rate that wandered
between roughly one run in six and one in eight across the samples taken. That
spread is not a specification; it is the reason the fix was settled with TSAN
rather than by counting clean runs, since no feasible number of clean runs
settles an event at that frequency. TSAN over the concurrency case reports
**data races on the pool's own reference count** — `nimIncRef` / `nimDecRef`
reached from `acquire` / `release` in two different worker threads — with the
`ref`, and **none** with the `ptr`. Nonzero versus zero is the result; the
*count* is schedule-dependent and varies run to run, so it is not written down
as something the build should reproduce. Every GC'd field behind the pointer is
touched only under the pool's lock (`dir` and `appId` are copied into locals
there before use), and the TSAN run is wired into `just test-sanitizers`.

**Who owns a pooled chain.** A pooled chain is owned, for its whole life, by the
process that CREATED it, which is always the pool's own process: the pool
creates every chain it manages and never adopts a foreign `SetHost`, and it is
not fork-inheritable — `acquire`, `release`, `close`, `destroySetPool` and the
lease's `collectFinal`, which is **every entry point that mutates anything**,
all refuse from any other process. There are five: `destroySetPool` was for one
round the only unguarded one, and since it is the only call that unlinks
*unconditionally* that made it the most destructive entry point in the module;
`collectFinal` closes the chain's admission. They refuse in five different
ways, because they have five different channels to report on:

| call | from a foreign process |
|---|---|
| `acquire` | hands back a dead lease: `available` is false, `refusal` is `prForeignProcess`. The only one that names the reason. |
| `release` | **silent no-op** — it returns `void` and a `SetLease` has no error channel, so the child cannot learn it did nothing. The lease is marked spent and the chain is left alone. |
| `close` | returns **-1**, distinct from the 0-or-more outstanding-lease count it returns in the owning process, and unlinks nothing. |
| `destroySetPool` | does **nothing at all** — no close, no sweep, no unlink, no `deinitLock`, no free — and leaves `p` **non-nil**. That is the channel: a destroy in the owning process nils `p`, so `p != nil` after the call is exactly "this process was refused". |
| `collectFinal` (lease) | closes nothing and returns an **empty** union with `complete = false`, the result's own "not evidence" channel. The parent's producers keep inserting. |

A fork child may not free even its own copy-on-write copy of the pool struct,
and that was decided rather than allowed. The memory is process-local, so
freeing it would harm nobody — but it buys nothing (a fork child's honest fates
are `_exit` and `exec`, both of which drop the address space anyway) and costs
three things: `deinitLock` is `pthread_mutex_destroy`, which is undefined on the
LOCKED mutex a fork from a multi-threaded host can hand the child; nilling `p`
downgrades the child's next `acquire` from `prForeignProcess` to the misleading
`prClosed`; and a dangling pointer copy is a worse outcome than a live one. All
five guards sit **before** the first `withLock` for the same fork-from-a-
multi-threaded-host reason: a child that reached a `withLock` at all could
deadlock on a mutex copied in the locked state. That is a statement about those
five and not about the whole module: `stats`, `idleChains` and `leasedChains`
are read-only and deliberately unguarded, and they *do* take the lock — so a
fork child that merely inspects a pool it is forbidden to use can still block on
it. Read-only, so outside the ownership rule; inside the deadlock hazard, so
named here rather than left to be discovered.

Refusing is a correctness rule, not
hygiene: the mapping is `MAP_SHARED`, so a child that "released" an inherited
lease would mark the consumer gone on a chain the PARENT is still serving an
action with, and every producer of that action would start fast-failing,
silently. An unguarded `destroySetPool` is worse still, and was measured to be:
with the parent mid-action, a child's destroy unlinked the parent's anchor, and
the parent's next producer could not `attachProducer` at all — where the stray
`markConsumerGone` at least fails *visibly* with `emConsumerGone`, an unlinked
anchor leaves the action unmonitored with nothing to say so. Note what the rule
is NOT about: `reset` re-points `ShOffConsumerPid`
at the calling process, but that field is **write-only in this library** — the
reaper takes its owner pid from the shard file's NAME, which `reset` never
touches. So the identity that decides a chain's fate is the create-time one, and
keeping the pool's process the only one that ever touches a pooled chain is what
keeps the two from diverging.

**What the pool does with a refusal**, since `reset`'s six statuses are not
interchangeable: `rsBusyProducers` is transient and is RETRIED (the refusal
count rides on the idle entry across acquires, so retries are spread over real
time), but only up to a budget — a detached descendant that never exits, the
orphaned-descendant shape, would otherwise wedge the pool on one chain forever.
`rsProducersUntracked` and `rsGenerationExhausted` RETIRE the chain, because
neither can be relied on to clear and a chain that quietly stops recycling for
the life of the host is worse than one chain's lost capacity. `rsInvalidRunId`
refuses the ACQUIRE and touches no chain: it is a caller fault, and the naive
"anything but `rsReset` ⇒ retire" would destroy a good chain for a bad argument.
Retiring UNLINKS the shard files rather than leaving them to the reaper, which
collects only when the owner pid is dead — and the owner is the pool's process,
alive by construction.

The lifecycle has its own formal artifact: `verification/tla/shm_gset_pool.tla`
checks that no two in-flight actions share a chain, that no chain is handed out
whose generation did not advance, that a leased chain is never recycled under
its holder, that retirement is final, that no chain is lost track of, and that a
permanently unrecyclable chain is retired rather than kept. Each mechanism can
be switched off from the same module and the resulting violation observed.

### `runId` is out of the filename — **landed**

Shards used to be named `{appId}~{runId}.{boot}.{pid}.shardN`, with the reaper
splitting the run identity back out of the name. A recycled chain would then
either carry a **stale `runId`** — breaking reaper attribution and making the
on-disk shards misreport which run produced them — or have to be renamed on
every reuse, giving back part of the saving.

That is now decoupled, ahead of recycling as planned:

- anchors are `{appId}~{chainSeq}.{boot}.{pid}.shardN`; the name carries only
  what the reaper needs to SCOPE (`appId`) and to judge STALENESS (boot, owner
  pid), plus an opaque `chainSeq` that keeps one owner's chains distinct and
  carries no identity;
- `runId` is a length-prefixed field in the shard header (`ShOffRunId`,
  `RunIdMaxBytes` = 120), written by `createSetT` and authoritative in shard0 —
  the field `reset` re-stamps in place;
- `runId(chain)` reads it back (owner or attached producer), and
  `reapStaleSegmentsDetailed` reports it per collected chain
  (`runIdFromHeader` distinguishes a header read from the legacy fallback);
- the header layout revision lives in the **magic** (`ShmGSetMagic`, revision 2)
  rather than in each policy's `keyFormatVersion`, because the layout moved for
  every key discipline at once;
- a **legacy** chain (`ShmGSetMagicV1`, runId in the name) keeps the same name
  SHAPE, so it is still scoped, judged and collected by the ordinary staleness
  rule. It can no longer be attached, so being reaped once stale is the only
  outcome that does not leak it.

### Version skew is diagnosable

A header layout revision has now moved three times, and the first time it broke
SILENTLY: a producer built against the other revision simply reported
"unavailable", the edge graded `mcIncomplete`, and the dependency set came back
EMPTY with no error anywhere. Conservative — never a false cache hit — but
invisible. Three surfaces now make it legible, without changing that
conservative behaviour:

- `attachFailure` on `ShmGSetT` / `SetProducer` names WHY an attach failed, and
  `afLayoutSkew` (a genuine shm_gset shard of another header layout revision) is
  a different answer from `afNotAShard`, `afWrongBoot`, `afKeyDisciplineSkew`,
  `afMissing`, `afTruncated`, `afRecycling`. It is a QUERY and not a new
  `EmitStatus` value on purpose: consumers `case` over `EmitStatus`
  exhaustively, so a new value there would break their build rather than inform
  it.
- `shardLayoutRevision(path)` answers "which revision wrote this file?" for
  anyone, from the path alone, reading only the magic at offset 0 — whose
  position and frozen high bytes (`ShmGSetMagicBase`) are the one thing common
  to every revision.
- `producerAttaches` is the HOST-side half, and the only one that can see the
  direction that actually bit: a producer built against an OLDER layout cannot
  report into a file whose shape it does not know, so what is observable is what
  it never did. *elements == 0 AND producerAttaches == 0*, for an action that
  spawned processes, is the fingerprint of a skewed (or un-injected) producer;
  *elements == 0 AND producerAttaches > 0* means the producers really did attach
  and really did observe nothing. It is generation-stamped, so a recycled chain
  starts the count clean.

Honest limit: a build that predates a diagnostic cannot emit it, so the
`attachFailure`/`shardLayoutRevision` pair is effective from revision 3 forward
and in both directions between any two revisions that have it.

## Verification obligations

This is a lock-free, **multi-process**, weak-memory, crash-exposed data
structure. Its dangerous bugs are memory-ordering and interleaving-window
defects that an x86 stress run passes for months and that surface only on
ARM64, under a rare schedule, at a different mapping base, or after an unlucky
kill. Functional tests alone are therefore insufficient, and the verification
plan is held to the obligations below. Two rules apply to all of them: every
atomic carries a documented memory order and a test that pins it, and the
model-checked core is the **same compilation unit that ships**, not a
paraphrase of it. Other files cite these obligations by letter
(`verification/README.md` records what ran and what could not):

- **(a) Formal / exhaustive checking, before trusting any stress run.**
  - A **TLA+ model** of the protocol (slot-claim, probe run, arena reserve,
    shard append, reader union, reaper), checked with TLC for the safety
    invariants — no lost element, no phantom element, the reader always
    observes a valid union, probe runs are never corrupted, the shard chain
    never loses a linked shard, the reaper never reaps a live run — and for
    the liveness properties (every intended insert eventually becomes visible;
    no producer is stuck).
  - **Stateless model checking under weak memory** of the extracted C11
    atomics core with GenMC, CDSChecker and Nidhugg: exhaustive over
    interleavings *and* C11 relaxed-memory reorderings, on a deliberately tiny
    table (few slots, forced hash collisions, two or three producers). This is
    what catches a missing acquire/release on an x86 machine.
  - **Litmus tests** (`herd7`) for each release→acquire pair the code relies
    on — slot publish, arena-offset publish, shard-link publish, the
    consumer-liveness token — under each architecture's memory model (x86-TSO,
    ARMv8, RISC-V).
- **(b) Position independence.** A shard is mapped at different virtual
  addresses in different processes, so any absolute pointer stored in shared
  memory is a bug: every intra-shard reference is an offset. Tested by mapping
  a shard at deliberately different bases in producer and consumer
  (`MAP_FIXED`) and asserting identical results, plus a debug assertion that
  rejects any stored value that falls in the mapping's own address range.
- **(c) Structure-specific adversarial interleavings**, each driven
  deterministically through the schedule hooks (`-d:shmGSetScheduleHooks`) and
  also run as randomised stress: two producers racing one empty slot for
  different elements; forced-collision probe runs; torn element visibility (a
  reader must never see a published slot whose bytes are not fully visible);
  arena reserve/write/publish ordering and arena exhaustion; an insert into an
  older shard after a newer one was linked; two producers growing the chain at
  once (exactly one wins, the loser's file is never leaked); and the reaper
  racing a run that is just starting, a live owner's freshly linked shard, and
  the consumer's own restart.
- **(d) Crash / fault injection across real processes** (fork, not threads).
  `SIGKILL` producers at every publishing point — mid slot-claim, mid arena
  write, mid shard link, mid shard0 initialisation — and require the
  consumer's union to stay correct: torn slots skipped, unpublished arena
  offsets ignored, an allocated-but-unlinked shard ignored, a linked but
  partly filled shard unioned up to what was published. Any lock must recover
  from a dead owner. Tiny shards force constant growth; injected delays widen
  every window.
- **(e) Producer ordering in the capture shim.** The property that a monitored
  process never receives observed data before the corresponding element is
  published belongs to the producer (io-mon's shim), not to this library. It
  is listed so the letters stay stable, and is verified there.
- **(f) End-to-end oracle and long randomised soak.** Every run checks a
  ground-truth oracle: each producer logs the elements it intended to insert,
  and the final union must equal the union of those logs exactly — zero loss,
  zero phantom — with no dangling arena offset and every loss or growth-failure
  counter at zero. The soak runs that oracle at scale under randomised
  scheduling (`rr` chaos mode), for hours, on both x86 and ARM64.
- **(g) Dynamic race detectors.** ThreadSanitizer on a single-process *thread*
  harness running the same atomics (TSAN does not cross the process boundary,
  so it validates the algorithm, never the multi-process layer — the two are
  kept separate); ASan/UBSan for arena and mapping bounds; Valgrind DRD and
  helgrind as a second, independently implemented happens-before detector.

**The ARM64 requirement.** All of the above applies on ARM64 as well as on
x86-64, because x86-TSO forbids most of the reorderings that ARMv8 allows: an
ordering bug can pass every x86 run and fault only on ARM hardware such as
Apple silicon. Where an obligation can only be met on real ARM64 silicon,
`verification/README.md` says so.

### What reset adds

Reset is a lock-free, multi-process, weak-memory, crash-exposed operation, so it
enters the **same regime as `insert`** — the model-checked core must be the
shipped compilation unit. Additions, one per hazard described under "Reset and
recycling":

- **TLA+** — two new safety invariants: *no element inserted before reset N is
  ever visible after reset N* (no cross-generation leakage), and *no element
  inserted after reset N is lost*. Plus: the liveness token is never observable
  as gone under the current generation.
- **GenMC / CDSChecker** — generation bump racing concurrent inserts on a tiny
  forced-collision table; exhaustive over C11 reorderings.
- **Litmus (`herd7`)** — the liveness-rearm → generation-publish release/acquire
  pair, per architecture model, alongside the existing four.
- **Quiescence refusal** — assert `reset` actually REFUSES with a live attached
  producer, including a detached/daemonized descendant that outlived its root.
  A precondition nobody enforces is a comment.
- **Kill injection mid-reset**, at every publish point: the chain reads as
  fully-old or fully-new, never half, and no shard file leaks.
- **Recycle soak** — N successive recycles with disjoint input sets; the oracle
  is that each generation's union equals exactly its intended set. This is the
  end-to-end proof that recycling cannot cross-attribute.
- **ARM64 as well as x86**, as for every obligation above.

The artifacts are all in place: `tests/test_shm_gset_reset.nim` (16 cases, real
forked producers, a `setsid`-detached grandchild, real `SIGKILL` at every publish
point), `tests/test_shm_gset_version_skew.nim` + `tests/helpers/v2_producer.nim`
(a separate binary speaking the rev-2 contract, because a version skew is a
disagreement between two BUILDS), `verification/tla/shm_gset_reset.tla`,
`verification/core/shm_gset_reset_core.c` (+ its `-DRELAXED_SEAL` control) and
`verification/litmus/reset-*.litmus`.

Both of the previously-open items have moved, one fully and one partly:

- **GenMC / CDSChecker / Nidhugg / herd7 are still absent from nixpkgs — so this
  repo packages them.** `flake.nix` + `nix/*.nix` build all four against a
  pinned nixpkgs, and the committed `flake.lock` is what makes the results
  reproducible instead of dependent on the machine's flake registry. The litmus
  and stateless-model-checking artifacts are now **RUN**, and one of them
  (GenMC on the RELAXED_SEAL reset core) produces the `m6` counterexample the
  TLA+ model could not even express. Full results in `verification/README.md`.
- **The ARM64 arm is PARTLY met.** The memory-ordering half is done formally:
  `verification/litmus/arch/*.AArch64.litmus` proves every shipped publish pair
  and the seal handshake Forbidden under `aarch64.cat`, and proves their
  downgrades ALLOWED there while x86-TSO forbids them — the "passes on x86,
  faults on Apple silicon" asymmetry, demonstrated rather than asserted. What
  remains open needs real silicon: the multi-hour ARM64 soak of obligation (f),
  an aarch64 Nim toolchain for the library itself (only the C cores cross-build
  today), and a real ARM64 kernel. `just verify-aarch64` remains a
  **functional** qemu-user check, and its `-DRELAXED_SEAL` control reporting
  ZERO is still exactly how you can tell qemu is not modelling the store
  buffer.

## Test & benchmark

```bash
just test     # functional + multi-process concurrency (or: nimble test, once committed)
just verify   # the whole formal / weak-memory tier, all tools from flake.nix
just bench    # transport head-to-head vs nim-shm-queue (needs ../nim-shm-queue)
```

Both runners cover the SAME suite — 101 `[OK]` / 0 `[FAILED]` / 0 `[SKIPPED]`
each — and that is enforced rather than trusted. They diverged for months
(`just test` 101, `nimble test` 85: four files were registered in the Justfile
alone, including the SIGKILL fault-injection battery of obligation (d)),
unnoticed because `nimble` was not installed anywhere and `nimble test` simply
exited 127.
`nimble` is in `flake.nix` now, and `just check-runner-parity` —
`scripts/check-runner-parity.sh`, the first step of BOTH runners — fails if the
two disagree on which `tests/**/*.nim` they compile, on the flags any of them is
compiled with, on whether a file is RUN (`-r`) as opposed to merely built, or if
a `.nim` file under `tests/` is registered with neither.

Those last two are the ways the first version of the gate could be defeated
while still reporting OK. `-r` is checked separately from the flags, because a
file one runner runs and the other only builds keeps both the file set and the
flag set identical while silently stopping the execution of every case in it —
and a `-r` dropped from *both* sides is the same defeat, so a registered file
that neither runner runs is an error too. Discovery is `tests/**/*.nim` at any
depth and under any name, rather than `tests/test_*.nim` at depth 1: a
`tests/keyed/` subdirectory or a file called `soak_probe.nim` is an ordinary
thing to add, and under the old scope either would have been registered with
neither runner and reported as OK. A `.nim` file under `tests/` is accounted for
by being registered with both runners, by being imported (transitively) by a
registered compile — `tests/ac_index_model.nim` is the reference-model module
three tests share — or by being a `tests/helpers/` fixture program that
something in the repo drives.

`just verify` fans out to `verify-tla`, `verify-core`, `verify-litmus`,
`verify-models`, `verify-cdschecker` and `verify-aarch64`; every tool comes from
this repo's pinned flake rather than `nix shell nixpkgs#…`.

## Status

Implemented: file-backed, position-independent, sharded growth, intern arena,
single-threaded merge, reaper, schedule hooks, reset/recycling and the host-side
pool. The verification tier of "Verification obligations" is in place;
`verification/README.md` records what ran, and the ARM64 items that still need
real ARM64 hardware.

Apache-2.0.
