## `nim-shm-gset` — a shared-memory, lock-free, grow-only SET (G-Set).
##
## Domain-free (like `nim-shm-queue` Layer 1): the element is an opaque byte
## blob; io-mon (or any consumer) supplies the encoding. This library knows only
## bytes. It is io-mon's lossless dependency-capture transport: a structure that
## DEDUPLICATES AT THE SOURCE so a probe storm (the same path stat'd thousands
## of times) collapses to *distinct* elements, making backpressure moot
## (re-observing an element is a probe that finds it present and writes
## nothing).
##
## The LF-n requirement labels used throughout (LF-1 loss-freedom, LF-2 fail
## fast without a consumer, LF-4 no hang against a dead consumer, LF-5 oversize
## is not loss) are defined in README.md, "Requirement labels".
##
## MODEL — a state-based (convergent) CRDT: a bounded join-semilattice under
## UNION. Insert is idempotent; nothing is ever deleted; merge is set union and
## therefore order-independent. **Pure membership**: the only shared-memory
## mutation of the set itself is an idempotent slot-claim (CAS an empty slot to
## an element-record offset). There is NO per-element mutable value, so the
## lost-update / join-on-a-live-slot race class does not exist. The counters
## around a claim (arena bump, occupancy, loss, inserts in flight) are atomic
## read-modify-writes on shard0's header, made only by an insert that claims or
## loses an element, never by a duplicate.
##
## IMPLEMENTATION — a lock-free open-addressed hash table, **file-backed** (one
## file per shard, `mmap(MAP_SHARED)`; "persists" == "the file exists",
## decoupled from mapping count, surviving producer death and `exec` — the
## cross-OS lifetime of README "Cross-OS lifetime"). It is
## **position-independent**: the only things stored in shared memory are OFFSETS
## (a slot holds the byte offset of its element record within the same shard)
## and COUNTS (the chain length); there is NO absolute pointer in shared memory,
## so the segment maps correctly at a different virtual base in every process
## (verification obligation (b), README "Verification obligations").
##
## GROWTH BY SHARDING, not migration (README "Growth by sharding"): when the
## newest shard crosses a load threshold, a producer atomically links a NEW,
## larger shard file onto the chain and inserts continue there. Producers that
## have not noticed keep writing older shards — harmless, because there is no
## migration to race and the single-threaded reader unions ALL shards (README
## "The single-threaded union reader"). The chain/control block lives in the
## FIRST shard (`shard0`, the well-known name), which is never migrated (only
## appended past). Publish-before-write: a new shard file is fully initialised
## and linked under its final name BEFORE the chain-count hint is bumped, so a
## producer that dies right after linking cannot strand data the reader can't
## discover (the reader also directory-scans).
##
## An INTERN ARENA (append-only bump allocator) holds the variable-length element
## bytes; a slot references its record by offset. No hot-path heap allocation on
## insert (the caller supplies the blob; the record is memcpy'd into the arena).
##
## ============================================================================
## KEY DISCIPLINE IS A PARAMETER (`ShmGSetT[K]`)
## ============================================================================
##
## The structure separates three projections of one element that used to be
## conflated:
##
## 1. **the bytes stored** — the whole `blob` the caller hands to `insert`; it is
##    memcpy'd verbatim into the arena and handed back verbatim by every reader;
## 2. **the bytes hashed** — the element's PRIMARY KEY, a contiguous sub-range of
##    the element chosen by `primaryKeySpan`. The home slot is
##    `hashKey(primaryKey) and mask`, so **all elements sharing a primary key
##    share a home slot** and, under linear probing with no deletion, occupy one
##    contiguous probe run. `withPrimaryKey` walks exactly that run — the run IS
##    the enumeration; there is no stored chain and no pointer update;
## 3. **the thing compared** — element IDENTITY, decided by `identityFp` (a
##    64-bit fast-reject fingerprint kept in the arena record) plus `identityEq`
##    (the authoritative comparison). Two elements that compare identical are
##    interchangeable, so the slot-claim stays idempotent.
##
## `K` is a phantom type parameter carrying nothing at runtime; the hooks are
## ordinary overloads on `typedesc[K]`, resolved and inlined at instantiation —
## no vtable, no indirect call, no heap, nothing added to shared memory. The
## default policy `IdentityKey` makes all three projections the identity (key ≡
## element), which is io-mon's discipline; `ShmGSet* = ShmGSetT[IdentityKey]`, so
## io-mon's API, probe behaviour and on-disk bytes are unchanged.
##
## A policy may also enlarge the per-chain control block
## (`extraControlWords`) — e.g. for a generation counter used to order
## tombstones — and MUST override `keyFormatVersion` so a chain written under one
## key discipline is never attached under another (`headerCheck` rejects it).
##
## ============================================================================
## RECYCLING (`reset`)
## ============================================================================
##
## The chain carries a GENERATION, authoritative in shard0 and published by one
## release store. Every slot entry packs `(generation shl 32) or offset`, and
## every per-shard counter (arena bump pointer, occupancy, growth failures) is
## stamped the same way, so anything written under another generation reads as
## EMPTY and rebases itself on first use. Recycling a grown chain into a fresh
## empty set is therefore that single store — O(1) at any chain size, with the
## already-grown shards kept — which is what makes a long-lived host able to
## hand one chain to action after action instead of growing a new one each time.
##
## It is CONSUMER-ONLY and it REFUSES rather than trusting its caller: a
## producer between its arena reserve and its slot publish when the generation
## flips would land bytes in the recycled set, attributed to the NEXT action.
## `reset` checks a producer registry, seals the window between that check and
## the commit, re-arms the consumer-liveness token before the commit, and writes
## the new run identity into the runId slot the NEXT generation selects, so a
## crash leaves the chain fully-old or fully-new. See `reset` and README.md
## ("Reset and recycling").
##
## Deterministic SCHEDULE HOOKS (`shm_gset/hooks`, test-only
## `-d:shmGSetScheduleHooks`) seam every CAS/publish site so the verification
## tier can drive interleavings without a retrofit.
##
## Portability: Linux, macOS and Windows. Nothing about the ALGORITHM was ever
## POSIX-specific — it is offsets, C11 atomics and one shared file mapping, and
## none of the three needs a Unix — so the platform difference is confined to
## `shm_gset/platform`, which spells a dozen syscalls once per OS (`mmap` /
## `MapViewOfFileEx`, `unlink` / `DeleteFileW`, `flock` / `LockFileEx`, and so
## on). Read that module's header for the one place the two kernels genuinely
## disagree — deleting and renaming a file that is currently mapped — and for the
## measurement showing the "persists == the file exists" contract is met
## IDENTICALLY on Win32 rather than weakened to fit it.
##
## On any platform the shim does not cover, `shmGSetSupported` is false and every
## op reports unavailable (`supported=false` arm), so a caller degrades
## gracefully.

import std/times
import ./shm_gset/hooks
import ./shm_gset/platform
export hooks.SchedulePoint, hooks.scheduleHooksEnabled
when defined(shmGSetScheduleHooks):
  export hooks.setScheduleHook, hooks.ScheduleHook

const shmGSetSupported* = shmGSetPlatformSupported

const AppIdSep* = '~'
  ## Reserved separator between the caller-chosen appId and the rest of an anchor
  ## stem (`{appId}~{chainSeq}.{boot}.{pid}`). An appId MUST NOT contain it (see
  ## `validAppId` / `createSet`), so the reaper recovers the appId unambiguously
  ## by splitting the stem at its FIRST occurrence. This is what lets
  ## `reapStaleSegments` scope to ONE app and never touch (or even
  ## liveness-check) another app's segments.
  ##
  ## The stem carries ONLY what the reaper needs to SCOPE and to judge STALENESS:
  ## the appId, the creating boot id and the owner pid, plus an opaque
  ## `chainSeq` that makes two chains owned by one process distinct on disk. The
  ## run IDENTITY (`runId`) is NOT in the name — it lives in shard0's header
  ## (`ShOffRunId`), so a recycled chain can be re-stamped in place without
  ## renaming a single file and can never carry a stale name-borne runId.

func validAppId*(appId: string): bool =
  ## An appId is a filesystem-safe, separator-free tag. Reject empty, the
  ## reserved `~` separator, and the path separator `/` (which would break the
  ## `dir/stem` layout). Dots ARE allowed — the reserved separator makes them
  ## unambiguous.
  appId.len > 0 and AppIdSep notin appId and '/' notin appId

func alignUp*(n, a: int): int {.inline.} = (n + a - 1) and not (a - 1)

const
  ShmGSetMagicBase* = 0x5347_4D48_53_00_00'u64
    ## "SHM SG" with the layout-revision byte cleared. FROZEN FOR ALL TIME: the
    ## magic word sits at offset 0 in every revision that has ever existed and
    ## its high seven bytes are this constant, so ANY build can look at ANY
    ## shard file and answer "is this a shm_gset shard, and which header layout
    ## revision is it?" without understanding the rest of the file. That is what
    ## makes a version skew DIAGNOSABLE instead of merely fatal
    ## (`shardLayoutRevision`, `afLayoutSkew`).
  MagicRevisionMask* = 0xFFFF_FFFF_FFFF_FF00'u64
    ## Masks the layout-revision byte off a magic word, leaving the frozen
    ## `ShmGSetMagicBase` identity. FROZEN alongside it.
  ShmGSetLayoutRevision* = 4'u64
    ## THIS build's header layout revision (the magic's low byte).
    ##
    ## Revision 3 (reset/recycling): every slot entry is GENERATION
    ## STAMPED — the entry packs `(generation shl 32) or offset` instead of a
    ## bare offset — and the header gained the chain generation, the two
    ## alternating `runId` slots, the producer registry and the attach counters.
    ## A chain is recycled by bumping one word, so nothing in the shard files may
    ## be read without matching it against the current generation.
    ##
    ## Revision 4 (the final union): the consumer-liveness token holds the
    ## generation it admits inserts for instead of 1 (0 still means closed),
    ## and the header gained the count of inserts in flight, the count of
    ## inserts still in flight from a recycled generation, and the count of
    ## admission-checked inserts refused under the generation (see
    ## `collectFinal`). Same sizes and offsets otherwise. A revision-3 producer
    ## would take a token of 2 for "alive" under any generation and would not
    ## count its writes, so the host could neither wait for nor refuse it.
    ## That is why the revision moved: a producer and a host built from
    ## different revisions refuse each other (`afLayoutSkew`) instead of
    ## misreading the header, and both are rebuilt together.
  ShmGSetMagic* = ShmGSetMagicBase or ShmGSetLayoutRevision
  ShmGSetMagicV3* = ShmGSetMagicBase or 3'u64
    ## Revision-3 layout: this header without the in-flight, stale and refused
    ## counts, and a liveness token of 1 for "alive". Exported so the skew
    ## tests can write a genuine revision-3 shard.
  ShmGSetMagicV1* = ShmGSetMagicBase or 1'u64
    ## Revision-1 layout: no in-header `runId`, 128-byte header, and the runId
    ## carried in the FILE NAME.
  ShmGSetMagicV2* = ShmGSetMagicBase or 2'u64
    ## Revision-2 layout: in-header `runId` at a fixed offset, 256-byte header,
    ## un-stamped slot entries (a bare arena offset).
    ##
    ## Neither legacy magic is ever attached — `headerCheck` accepts only the
    ## CURRENT revision — but they ARE now distinguished from "not a shard at
    ## all": an attach that fails on the layout revision reports `afLayoutSkew`
    ## (see `attachFailure`), which is the difference between a diagnosable
    ## version skew and a silently empty dependency set. The reaper also does not
    ## test for these values: it reads any non-current magic as "no header
    ## identity" (`readAnchorRunId`) and falls back to the NAME component, so a
    ## legacy chain is still judged and collected by the ordinary staleness rule
    ## rather than skipped and leaked. Both constants are exported so the
    ## migration and skew tests can write out genuine legacy shards rather than
    ## stubs.
  ShmGSetFormatVersion* = 1'u32
    ## Format version of the DEFAULT (`IdentityKey`) key discipline. A policy
    ## with a different discipline must pick its own via `keyFormatVersion`.

type
  AttachFailure* = enum
    ## WHY an attach did not produce a usable view. `available == false` is the
    ## conservative outcome in every case (LF-2: the caller fails fast and never
    ## spills), but the REASONS are not interchangeable and one of them —
    ## `afLayoutSkew` — is a build/deploy fault rather than a runtime condition.
    ##
    ## WHY THIS EXISTS. Before it, a producer built against a different header
    ## layout than the chain it was handed simply returned "unavailable": the
    ## edge graded `mcIncomplete` and the dependency set came back EMPTY with no
    ## error anywhere. It degrades in the safe direction (never a false cache
    ## hit) but INVISIBLY, and a header layout revision has now moved twice. The
    ## enum makes the skew nameable at the point it is detected; `producerAttaches`
    ## makes its ABSENCE observable from the host side (see below).
    afNone                ## attached; `available` is true
    afBadPath             ## the path does not name a `.shard0` anchor
    afMissing             ## no such file, or it could not be opened
    afTruncated           ## smaller than one shard header: not a shard
    afMapFailed           ## `mmap` failed
    afNotAShard           ## the magic's frozen high bytes are wrong — this file
                          ## was never written by any version of this library
    afLayoutSkew          ## a genuine shm_gset shard of a DIFFERENT header
                          ## layout revision: this build and the writer disagree
                          ## about the on-disk shape. A VERSION SKEW.
    afKeyDisciplineSkew   ## right layout, different `keyFormatVersion` — the
                          ## chain was written under another key discipline
    afWrongBoot           ## created on a different boot: a stale segment the
                          ## reaper has not collected yet
    afRecycling           ## the chain was being RESET for the whole time this
                          ## attach waited. A producer of the action that just
                          ## ended; its evidence has already been read

# --- shard file header (offset-only, base-independent) ----------------------
#
# All 8-byte fields on 8-byte-aligned offsets. shard0 is authoritative for the
# control block (chainCount / growthFailed / consumer-liveness / runId); those
# fields are present but unused in shards > 0.
#
# `runId` is the chain's RUN IDENTITY and lives here rather than in the file
# name, so a chain can be re-stamped in place (recycling) without renaming its
# shard files, and so a reused chain can never carry a stale name-borne runId.
# It is a length-prefixed, NUL-padded byte field; only shard0's copy is
# meaningful (a growth shard is created by a PRODUCER, which does not know the
# runId, and writes length 0).
#
# There are TWO runId slots, selected by the low bit of the CURRENT GENERATION.
# `reset` stamps the new identity into the slot the NEXT generation will select
# — the one nothing is reading — and only then publishes the generation. The
# generation store is therefore the single commit point for the identity as well
# as for the contents: a crash anywhere before it leaves the chain FULLY OLD
# (old generation, old runId), and a crash after it leaves it FULLY NEW. A
# single in-place runId field could not give that: the window between rewriting
# it and bumping the generation is a chain whose old contents carry the NEXT
# action's identity, which is precisely the cross-attribution this design exists
# to prevent.
#
# GENERATION. `ShOffGeneration` is the chain's generation counter, authoritative
# in shard0 and published with a RELEASE store. Every slot entry, every arena
# bump pointer, every occupancy and growth-failure counter is stamped with the
# generation that wrote it and reads as EMPTY / ZERO under any other. Recycling
# a chain is therefore one store, independent of how large the chain grew.
const
  ShOffMagic* = 0                          # u64 (published LAST on init)
  ShOffFormatVersion* = 8                  # u32
  ShOffFlags* = 12                         # u32 (atomic; ShFlag* bits)
  ShOffCreatorBootId* = 16                 # u64
  ShOffShardId* = 24                       # u64
  ShOffCapacity* = 32                      # u64 (slot count, power of two)
  ShOffSlotsOff* = 40                      # u64 (byte offset of slot array)
  ShOffArenaOff* = 48                      # u64 (byte offset of arena)
  ShOffArenaCap* = 56                      # u64 (arena byte capacity)
  ShOffArenaUsed* = 64                     # u64 (atomic bump, GENERATION-STAMPED:
                                           #      (gen shl 32) or usedBytes)
  ShOffOccupied* = 72                      # u64 (atomic claimed-slot count,
                                           #      GENERATION-STAMPED)
  # control block (shard0 authoritative):
  ShOffChainCount* = 80                    # u64 (atomic; number of shards, >=1)
                                           #      NOT generation-stamped: the
                                           #      grown shards are exactly what
                                           #      recycling keeps.
  ShOffGrowthFailed* = 88                  # u64 (atomic; SIGNALLED saturation,
                                           #      GENERATION-STAMPED)
  ShOffConsumerPid* = 96                   # u64
  ShOffConsumerBoot* = 104                 # u64
  ShOffConsumerAlive* = 112                # u64 (atomic; the generation whose
                                           #      inserts are admitted, 0 =
                                           #      closed; re-armed by `reset`
                                           #      BEFORE the generation store)
  ShOffGeneration* = 120                   # u64 (atomic; THE RESET COMMIT POINT)
  ShOffProducerOverflow* = 128             # u64 (atomic; producers currently
                                           #      attached that could not claim a
                                           #      registry slot)
  ShOffProducerAttaches* = 136             # u64 (atomic, GENERATION-STAMPED;
                                           #      successful producer attaches
                                           #      under the current generation)
  ShOffResetSeal* = 144                    # u64 (SEQ_CST; nonzero while a reset
                                           #      is in progress — closes the
                                           #      attach-during-reset window,
                                           #      see `reset`)
  ShOffChainBudget* = 152                  # u64: the chain's total shard-byte
                                           # budget, set by the owner at
                                           # creation; 0 = none. Read by every
                                           # process that grows the chain
                                           # (`appendShardFile`). Was reserved
                                           # (zero) before, so a chain written
                                           # by an older build reads "none".
  ShOffInsertsInFlight* = 160              # u64 (SEQ_CST, GENERATION-STAMPED):
                                           # inserts between their raise (before
                                           # the reserve) and their lower (after
                                           # the publish or failure). Read by
                                           # `collectFinal`'s drain. Was reserved
                                           # (zero) before, so an older chain
                                           # reads "none in flight"; zero again
                                           # whenever nothing is in flight.
  ShOffStaleInFlight* = 168                # u64 (SEQ_CST, NOT stamped): inserts
                                           # still in flight from a generation
                                           # that has since been recycled. While
                                           # nonzero no arena is rebased (see
                                           # `reserveArena`).
  ShOffAdmissionRefused* = 176             # u64 (atomic, GENERATION-STAMPED):
                                           # admission-checked inserts refused
                                           # under the generation; nonzero keeps
                                           # its final union incomplete.
  # 184 .. 192 reserved
  ShOffRunIdSlots* = 192                   # two runId slots, `generation and 1`
  RunIdSlotBytes* = 128                    # [len u32][pad u32][120 bytes]
  RunIdSlotHdr* = 8                        # bytes before the runId content
  RunIdMaxBytes* = 120                     # capacity of one runId slot
  ShOffProducers* = 448                    # producer registry: one u64 pid per
                                           # entry, 0 == free (shard0 only is
                                           # authoritative, as for the rest of
                                           # the control block)
  MaxRegisteredProducers* = 128
  ShardHeaderSize* = ShOffProducers + MaxRegisteredProducers * 8   # 1472
  ShOffExtraControl* = ShardHeaderSize     # policy-declared extra control words
                                           # (u64 each) start here; shard0 is
                                           # authoritative, as for the rest of
                                           # the control block.

const
  SlotGenShift* = 32
    ## A slot entry is `(generation shl SlotGenShift) or offset`. The generation
    ## occupies the high 32 bits and the arena offset the low 32, so a shard file
    ## may not exceed `MaxShardBytes` and a chain may not exceed
    ## `MaxGeneration` recycles. Both bounds are ENFORCED rather than assumed —
    ## see `appendShardFile` (growth beyond the bound is a SIGNALLED saturation)
    ## and `reset` (`rsGenerationExhausted`).
  SlotOffMask* = (1'u64 shl SlotGenShift) - 1
  MaxShardBytes* = 1'u64 shl SlotGenShift
    ## Hard cap on one shard file, so every in-shard offset fits the low half of
    ## a slot entry. 4 GiB per shard; the chain as a whole is unbounded because
    ## it keeps sharding.
  MaxGeneration* = SlotOffMask
    ## The last usable generation. Generations start at 1 and never wrap: a
    ## chain that reaches this refuses further recycling (`rsGenerationExhausted`)
    ## and the caller creates a new chain. Wrapping would make a 4-billion-resets
    ## -old slot read as live under the reused generation — a cross-generation
    ## leak — and the alternative (scrubbing every slot on wrap) is both
    ## O(capacity) and NOT crash-atomic, since it destroys the old generation's
    ## contents before the commit point. Refusing is O(1), crash-safe, and the
    ## cost of a new chain once per 4.29e9 recycles is nil.
  GenerationNone* = 0'u64
    ## The generation of a freshly `ftruncate`d (all-zero) region. Never a live
    ## generation, so an un-stamped counter or slot reads as empty in every
    ## generation without anything having to initialise it.

func slotEntryGen*(entry: uint64): uint64 {.inline.} = entry shr SlotGenShift
func slotEntryOff*(entry: uint64): int {.inline.} = int(entry and SlotOffMask)
func packSlotEntry*(gen: uint64; off: int): uint64 {.inline.} =
  (gen shl SlotGenShift) or (uint64(off) and SlotOffMask)
func slotIsLive*(entry, gen: uint64): bool {.inline.} =
  ## A slot holds a live element of generation `gen` iff it was stamped with it.
  ## Generations start at 1, so this also rejects the never-written entry 0 and
  ## makes "reset" a single store rather than a walk over the slot array.
  entry != 0'u64 and slotEntryGen(entry) == gen

func genStampedValue*(word, gen: uint64): uint64 {.inline.} =
  ## Read a generation-stamped counter: its value under `gen`, or 0 if it was
  ## last written under a different generation (so `reset` need not touch it).
  if (word shr SlotGenShift) == gen: word and SlotOffMask else: 0'u64
func packGenStamped*(gen, value: uint64): uint64 {.inline.} =
  (gen shl SlotGenShift) or (value and SlotOffMask)

const ShFlagDrained* = 1'u32
  ## Header flag: every LIVE element of this shard has been copied forward into
  ## a newer shard, so readers may skip it (flattening and retirement; see index
  ## rule 5 in `tests/ac_index_model.nim`). Set by a flattener with a release
  ## CAS AFTER all copies succeed; never cleared.

const ShFlagChainRetired* = 2'u32
  ## Header flag, on SHARD0 only: the chain's owner has retired it and is
  ## unlinking (or has unlinked) its files, so no process may link a new shard
  ## into it. Set by `markChainRetired` while its caller holds the chain lock
  ## (`lockChain`), and read by growth under the same lock just before its
  ## link; never cleared, since retirement is final. A build that predates the
  ## flag ignores the bit, and grows the chain as before.

# One slot is a single u64 "entry": `(generation shl 32) or offset`, where
# `offset` is the absolute byte offset (within THIS shard's mapping) of the
# element's arena record. 0 == never written; an entry whose generation is not
# the chain's CURRENT generation is likewise empty. Published by ONE release CAS
# (empty-or-stale -> stamped offset), so a reader that acquire-observes a live
# entry also observes the fully-written record it points at.
#
# The generation lives IN the entry rather than beside it precisely so the claim
# stays a single-word CAS: a (generation, offset) pair in two words could not be
# claimed atomically, and a claim that is not atomic is a torn slot.
const SlotSize* = 8

# Arena record: [fp u64][len u32][pad u32][bytes...], 8-aligned. Self-contained,
# so the slot offset is the only reference needed (position-independent). `fp` is
# the element's IDENTITY fingerprint (`identityFp`), NOT its home-slot hash: it
# exists to fast-reject a probe before the byte compare, so it must discriminate
# elements that share a home slot. Under `IdentityKey` the two coincide, which is
# why io-mon's records are byte-identical to the pre-parameterisation format.
const
  ArenaRecFp* = 0                          # u64 identity fingerprint (never 0)
  ArenaRecLen* = 8                         # u32 element byte length
  ArenaRecBytes* = 16                      # element bytes start here
  ArenaRecHdr* = 16

func fingerprint*(blob: openArray[byte]): uint64 =
  ## 64-bit FNV-1a over the given bytes; the low bits pick the home slot and the
  ## full value fast-rejects a probe mismatch before the byte compare.
  result = 1469598103934665603'u64
  for b in blob:
    result = (result xor uint64(b)) * 1099511628211'u64

# ---------------------------------------------------------------------------
# KEY POLICY — the parameterisation.
# ---------------------------------------------------------------------------

type IdentityKey* = object
  ## The default key discipline: the primary key IS the element and identity IS
  ## byte equality. This is io-mon's discipline and reproduces the structure's
  ## original behaviour exactly (same home slot, same stored fingerprint, same
  ## probe sequence, same on-disk bytes).

proc primaryKeySpan*[K](_: typedesc[K];
    blob: openArray[byte]): tuple[a, b: int] {.inline.} =
  ## Inclusive `[a, b]` sub-range of `blob` holding the PRIMARY KEY — the bytes
  ## the home slot is derived from. Elements sharing a primary key share a home
  ## slot and hence one contiguous probe run (`withPrimaryKey`). An empty span is
  ## expressed as `b < a`.
  ##
  ## Default: the whole element. Override to make the structure a multimap keyed
  ## on a prefix/field of the element.
  (0, blob.len - 1)

proc hashKey*[K](_: typedesc[K]; key: openArray[byte]): uint64 {.inline.} =
  ## Hash of the PRIMARY-KEY bytes. `insert` applies it to
  ## `blob[primaryKeySpan]` and `withPrimaryKey` applies it to the caller's key
  ## bytes — the SAME function over the SAME bytes, so a lookup provably lands on
  ## the home slot an insert used. Never 0.
  fingerprint(key) or 1'u64

proc identityFp*[K](_: typedesc[K]; blob: openArray[byte];
    keyHash: uint64): uint64 {.inline.} =
  ## The 64-bit fast-reject fingerprint stored in the arena record. It must
  ## discriminate elements that SHARE a home slot, so the default hashes the
  ## whole element rather than reusing `keyHash` (which is constant across a
  ## run). `keyHash` is passed in so a policy whose key is the whole element can
  ## return it and hash only once. Never 0.
  fingerprint(blob) or 1'u64

proc identityFp*(_: typedesc[IdentityKey]; blob: openArray[byte];
    keyHash: uint64): uint64 {.inline.} =
  ## Key ≡ element, so the home-slot hash IS the identity fingerprint: one FNV
  ## pass per insert, and the stored record is byte-identical to the format that
  ## predates the parameterisation.
  keyHash

proc identityEq*[K](_: typedesc[K];
    stored, probe: openArray[byte]): bool {.inline.} =
  ## Authoritative identity comparison, reached only after `identityFp` matched.
  ## `stored` is a zero-copy view of the arena record; nothing is allocated.
  ## Default: byte equality. A policy that widens this MUST keep it an
  ## equivalence under which equal elements are interchangeable — the slot-claim
  ## keeps whichever it saw first.
  if stored.len != probe.len: return false
  if stored.len == 0: return true
  equalMem(unsafeAddr stored[0], unsafeAddr probe[0], stored.len)

proc keyFormatVersion*[K](_: typedesc[K]): uint32 {.inline.} =
  ## On-disk format version written into every shard header and required to
  ## match on attach. A policy that changes ANY of `primaryKeySpan`, `hashKey`,
  ## `identityFp`, `identityEq` or `extraControlWords` MUST override this, so a
  ## chain is never read under a different key discipline than it was written.
  ShmGSetFormatVersion

proc extraControlWords*[K](_: typedesc[K]): int {.inline.} =
  ## Number of extra u64 control words reserved in every shard header, right
  ## after the fixed `ShardHeaderSize` block (shard0's are the authoritative
  ## ones). They are opaque atomics the POLICY owns — e.g. a generation counter
  ## that totally orders tombstones against records, or a bypass counter.
  ## Default 0, which puts the slot array at `ShardHeaderSize` exactly.
  ##
  ## NOT where the CHAIN's recycling generation lives. That one is a field of
  ## the fixed header (`ShOffGeneration`), for two reasons: these words belong
  ## to the key discipline — the action-cache policy already uses word 0 for its
  ## own tombstone generation, which the library would have had to take over —
  ## and reserving one for every discipline would shift the slot array for all
  ## of them. The chain generation is a library-level concept that every key
  ## discipline needs, so it belongs in the header rather than in a
  ## policy-declared extension of it.
  0

func slotsOffFor*(extraWords: int): int {.inline.} =
  ## Byte offset of the slot array given a policy's extra control words. With 0
  ## extra words this is `ShardHeaderSize`, i.e. unchanged.
  alignUp(ShardHeaderSize + extraWords * 8, 64)

func shardFileSize*(cap, arenaCap: int; extraWords = 0): int {.inline.} =
  let slotsOff = slotsOffFor(extraWords)
  let arenaOff = alignUp(slotsOff + cap * SlotSize, 64)
  alignUp(arenaOff + arenaCap, 4096)

type
  InsertStatus* = enum
    isInserted    ## a NEW element was published into a slot
    isExists      ## the element was already present (idempotent no-op)
    isSaturated   ## growth failed, or the newest shard will not map: SIGNALLED, surfaced by consumer
    isUnavailable ## the set is not attached (portable no-op arm / attach failed)

  ResetStatus* = enum
    ## The outcome of `reset`. It is a RETURNED STATUS, not a `void` with a
    ## documented precondition, because reset's whole point is that it REFUSES:
    ## a precondition nobody enforces is a comment, and a refusal nobody can
    ## observe is the same thing one call frame later. The result is deliberately
    ## not `discardable` — silently ignoring `rsBusyProducers` and handing the
    ## chain to the next action is exactly the cross-attribution this guards.
    rsReset                ## recycled: a fresh, empty set under a new generation
    rsBusyProducers        ## REFUSED: at least one LIVE attached producer may
                           ## be mid-insert. TRANSIENT — it clears when those
                           ## processes exit. See `attachedProducers`.
    rsProducersUntracked   ## REFUSED: a producer attached when the registry was
                           ## full, so the chain never learned its pid and
                           ## cannot tell whether it is still running. Refusing
                           ## is conservative and costs only the recycling, but
                           ## unlike `rsBusyProducers` it may be PERMANENT (if
                           ## that producer died without detaching), so a pool
                           ## should retire this chain rather than retry it. It
                           ## needs more than `MaxRegisteredProducers`
                           ## simultaneously attached producers to arise at all.
    rsUnavailable          ## not a live, consumer-owned, attached chain
    rsNotConsumer          ## called on a producer view: reset is consumer-only
    rsInvalidRunId         ## the runId does not fit `RunIdMaxBytes`
    rsGenerationExhausted  ## this chain has been recycled `MaxGeneration` times;
                           ## it cannot be recycled again (create a new chain)

  FinalUnion* = object
    ## The result of `collectFinal`: the union that is evidence, and whether it
    ## is complete.
    elements*: seq[seq[byte]]  ## the merged distinct set, one walk of every
                               ## shard taken AFTER admission closed
    complete*: bool            ## true only when the drain finished: no live
                               ## producer in the registry and no insert in
                               ## flight. False when the bound ran out first,
                               ## when an admission-checked insert was refused
                               ## (a refused duplicate too: this can only
                               ## under-claim), when the chain was recycled or
                               ## retired during the call, or when the call was
                               ## refused (not a consumer, not attached); the
                               ## caller then reports the evidence as
                               ## incomplete, never as final

  ReapedSegment* = object
    ## One chain the reaper collected, with the identity it was ATTRIBUTED to.
    ## `reapStaleSegments` returns only the file count; this is the same walk
    ## with the attribution kept, for a caller that reports or audits what was
    ## collected.
    anchor*: string          ## path of the reaped shard0
    runId*: string           ## the chain's run identity
    runIdFromHeader*: bool   ## true  ⇒ `runId` was read from shard0's HEADER
                             ## false ⇒ the header was unreadable (a LEGACY
                             ##         rev-1 chain, a truncated leftover, or
                             ##         not a shard at all) and `runId` is the
                             ##         best-effort name component the old
                             ##         `{appId}~{runId}.{boot}.{pid}` scheme
                             ##         carried there. Never trust it as
                             ##         identity; it exists so a migration is
                             ##         diagnosable rather than opaque.
    boot*: uint64            ## creating boot id, from the NAME (staleness axis)
    ownerPid*: uint64        ## owner pid, from the NAME (staleness axis)
    filesRemoved*: int       ## shard files unlinked for this chain

func validRunId*(runId: string): bool =
  ## A runId must fit the fixed-size header field (`RunIdMaxBytes`). It is
  ## otherwise unconstrained — dots, tildes and path separators are all fine now
  ## that it is not part of any file name. `createSetT` REFUSES a longer one
  ## rather than truncating: a silently shortened identity is a
  ## misattribution waiting to happen.
  runId.len <= RunIdMaxBytes

when shmGSetSupported:
  import std/[monotimes, os, sets, strutils]
  when not defined(windows):
    from std/posix import Stat, stat, errno, ENOENT, ENOTDIR

  type
    ShmBase = ptr UncheckedArray[byte]

    ShardMap = object
      base: ShmBase
      size: int
      cap: int
      slotsOff: int
      arenaOff: int
      arenaCap: int
      retired: bool   ## this handle found the shard's file KNOWN absent while
                      ## the index was already below the chain count, so the
                      ## shard was retired and its index is never probed again
                      ## (see `openShard`). Only ever set while `base` is nil.

    ShmGSetT*[K] = object
      ## An attached view of a run's shard chain, under key discipline `K`
      ## (a phantom parameter: it carries no runtime state and adds nothing to
      ## shared memory). `available` is false on any create/attach failure.
      ## Multi-producer, single-reader.
      available*: bool
      isConsumer: bool
      dir*: string
      basePrefix: string        ## dir/{appId}~{chainSeq}.{boot}.{pid}
      path0*: string            ## shard0 path — the well-known REPRO_MONITOR name
      boot: uint64
      shards: seq[ShardMap]     ## index == shardId; lazily mapped
      tmpCtr: int
      failure: AttachFailure    ## why `available` is false (see `attachFailure`)
      lastOpenAbsent: bool      ## set by every FAILED `openShard`: true iff the
                                ## shard's file is known not to exist (retired),
                                ## false when it is present, or its presence
                                ## could not be determined. Read by
                                ## `noteUnmappableShard` right after the call.
      producerPid: uint64       ## the pid that claimed `producerSlot`. A FORKED
                                ## child inherits this handle verbatim, so the
                                ## release path compares it against the caller's
                                ## own pid — see `unregisterProducer`.
      producerSlot: int         ## registry index claimed by this producer view;
                                ## -1 == attached but UNREGISTERED (the registry
                                ## was full — counted in `ShOffProducerOverflow`),
                                ## -2 == not a registered producer at all
                                ## (a consumer view, or never attached)
      noGrowShard0: ShardMap    ## shard0's mapping, copied once a producer
                                ## attach succeeds, for `insertNoGrow`. A plain
                                ## field, not `shards[0]`: `shards` is a seq
                                ## that `openShard` may reallocate, and a signal
                                ## handler must never read through it.
      noGrowReady: bool         ## (atomic) `noGrowShard0` is valid. Set after
                                ## the copy, cleared before `detach` unmaps.

    ShmGSet* = ShmGSetT[IdentityKey]
      ## The io-mon instantiation: key ≡ element. Same type, same layout, same
      ## API and same on-disk bytes as before the parameterisation.

    ElemView* = object
      ## A zero-copy view of one published element, valid while the shard stays
      ## mapped. Nothing is allocated to produce it — this is what lets the read
      ## path enumerate a probe run without touching the heap.
      data*: ptr UncheckedArray[byte]
      len*: int
      shardIndex*: int
      slotIndex*: int

  template bytes*(v: ElemView): openArray[byte] =
    ## The element's bytes as a zero-copy `openArray`.
    v.data.toOpenArray(0, v.len - 1)

  proc toBytesSeq*(v: ElemView): seq[byte] =
    ## Materialise a view (allocates — for tests and cold paths only).
    ##
    ## Deliberately NOT named `toSeq`: this module is imported unqualified by
    ## consumers (io-mon, reprobuild), and an exported `toSeq` participates in
    ## overload resolution against `std/sequtils.toSeq` at every call site in
    ## those consumers. A `toSeq(someIterator(x))` there then resolves to this
    ## proc and fails with "attempting to call routine", which is a confusing
    ## error a long way from its cause.
    result = newSeq[byte](v.len)
    if v.len > 0: copyMem(addr result[0], v.data, v.len)

  # --- offset-addressed atomics (C11/GCC builtins) --------------------------
  template atField(base: ShmBase; offset: int; T: typedesc): ptr T =
    cast[ptr T](addr base[offset])

  proc loadU64Acquire(base: ShmBase; off: int): uint64 {.inline.} =
    atomicLoadN(atField(base, off, uint64), ATOMIC_ACQUIRE)
  proc loadU64Relaxed(base: ShmBase; off: int): uint64 {.inline.} =
    atomicLoadN(atField(base, off, uint64), ATOMIC_RELAXED)
  proc storeU64Relaxed(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(atField(base, off, uint64), v, ATOMIC_RELAXED)
  proc storeU64Release(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(atField(base, off, uint64), v, ATOMIC_RELEASE)
  proc casU64(base: ShmBase; off: int; expected: var uint64;
      desired: uint64): bool {.inline.} =
    atomicCompareExchangeN(atField(base, off, uint64), addr expected, desired,
      false, ATOMIC_ACQ_REL, ATOMIC_ACQUIRE)
  proc fetchAddU64(base: ShmBase; off: int; d: uint64): uint64 {.inline.} =
    atomicAddFetch(atField(base, off, uint64), d, ATOMIC_SEQ_CST) - d
  proc fetchSubU64(base: ShmBase; off: int; d: uint64) {.inline.} =
    discard atomicSubFetch(atField(base, off, uint64), d, ATOMIC_SEQ_CST)
  # SEQ_CST trio, used for the two store-buffer (Dekker) handshakes. The first
  # is the reset-seal / producer-registration one: reset stores the seal then
  # reads the registry, a producer claims a registry entry then reads the seal.
  # The second is admission (`collectFinal`): the consumer stores "gone" then
  # reads the in-flight count, an admitted insert raises the in-flight count
  # then reads the consumer-liveness token. In both, the outcome "neither sees
  # the other" is permitted by acquire/release AND by x86-TSO; only a total
  # order over the four accesses forbids it. The first costs once per attach
  # and once per reset. The second is on the insert path, but only for an
  # insert that claims a slot or sets a loss marker: it raises and lowers the
  # in-flight count (two CAS on shard0's header). A duplicate touches neither.
  # The stale in-flight word rides on the same total order: a raise that moves
  # an older generation's count adds it to the stale word and then moves the
  # in-flight word on, and `staleWritersPossible` reads the in-flight word and
  # then the stale word, so it cannot read the count in neither.
  proc loadU64Seq(base: ShmBase; off: int): uint64 {.inline.} =
    atomicLoadN(atField(base, off, uint64), ATOMIC_SEQ_CST)
  proc storeU64Seq(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(atField(base, off, uint64), v, ATOMIC_SEQ_CST)
  proc casU64Seq(base: ShmBase; off: int; expected: var uint64;
      desired: uint64): bool {.inline.} =
    atomicCompareExchangeN(atField(base, off, uint64), addr expected, desired,
      false, ATOMIC_SEQ_CST, ATOMIC_SEQ_CST)
  proc loadU32Acquire(base: ShmBase; off: int): uint32 {.inline.} =
    atomicLoadN(atField(base, off, uint32), ATOMIC_ACQUIRE)
  proc storeU32Relaxed(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(atField(base, off, uint32), v, ATOMIC_RELAXED)
  proc storeU32Release(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(atField(base, off, uint32), v, ATOMIC_RELEASE)
  proc casU32(base: ShmBase; off: int; expected: var uint32;
      desired: uint32): bool {.inline.} =
    atomicCompareExchangeN(atField(base, off, uint32), addr expected, desired,
      false, ATOMIC_ACQ_REL, ATOMIC_ACQUIRE)

  proc bootId*(): uint64 =
    ## Per-boot identity — the value the header guard compares a shard's
    ## creator against, so that a chain surviving in a file-backed directory
    ## across a REBOOT is judged stale and recreated rather than read.
    ## Never zero.
    ##
    ## IT MUST BE CONSTANT FOR THE LIFE OF A BOOT, and on macOS it was not. The
    ## fallback below is `now()`, which changes every second, so on Darwin two
    ## processes attaching a chain one second apart disagreed about the boot and
    ## the second one judged a perfectly live chain stale. For io-mon that was
    ## invisible — its dependency-capture channel is Linux-only and reads
    ## `/proc/sys/kernel/random/boot_id`. For a chain that is HOST-WIDE and
    ## LONG-LIVED, as reprobuild's action-cache index is, it is fatal in a quiet
    ## way: every engine start recreates the chain empty, the tier is
    ## permanently cold, and nothing reports an error because a cold index is
    ## indistinguishable from a new one. Measured before the fix: insert an
    ## element, wait three seconds, attach from another process — `available`
    ## is true and the element count is zero.
    ##
    ## `kern.boottime` is the authoritative answer on Darwin: a `struct
    ## timeval` fixed at boot, to microsecond resolution, so it also
    ## distinguishes two boots inside one second. The wall-clock fallback is
    ## kept only for a platform that has neither source; on such a host a chain
    ## is recreated more often than it needs to be, which costs a warm-up and
    ## never correctness.
    ##
    ## WINDOWS inherits that lesson rather than repeating it: the obvious
    ## primitive there, `GetTickCount64`, is an UPTIME — a duration, not an
    ## identity — so two processes started a second apart read different values
    ## for the same boot, which is precisely the Darwin defect. The boot instant
    ## the kernel records is used instead, less the clock steps it has absorbed
    ## since (`BootTime - BootTimeBias`), so setting the clock does not move it
    ## either. See `platformBootId` and `windowsBootIdFrom`.
    ##
    ## The per-OS source lives in `shm_gset/platform`; this proc is the
    ## documented contract it satisfies.
    platformBootId()

  const
    GrowthFactor* = 4       ## per-shard capacity multiplier (4 to 8)
    LoadNum = 1
    LoadDen = 2             ## grow at load factor 0.5 (short probe chains)

  # --- mmap plumbing --------------------------------------------------------

  when defined(shmGSetScheduleHooks):
    var forcedNextMapBase {.threadvar.}: pointer
    proc setForcedNextMapBase*(p: pointer) =
      ## TEST-ONLY (verification obligation (b)): force the NEXT shard mapping
      ## to land at a deliberately chosen base — `MAP_FIXED` on POSIX, the
      ## `lpBaseAddress` argument of `MapViewOfFileEx` on Win32 — so a test can
      ## prove the segment is position-independent (offsets only, no absolute
      ## pointers) even at a base of the test's choosing. The hint is consumed
      ## by one map and cleared.
      ##
      ## A chosen base must satisfy `shmGSetMapBaseAlignment`, which is 4 KiB on
      ## POSIX and 64 KiB on Win32 (the allocation granularity; a merely
      ## page-aligned base is rejected with ERROR_INVALID_ADDRESS). A test picks
      ## its address from that constant rather than hard-coding a POSIX-legal
      ## one.
      forcedNextMapBase = p

  const shmGSetMapBaseAlignment* = mapBaseAlignment
    ## The alignment `setForcedNextMapBase` requires of a chosen base on this
    ## platform. Exported because it is a real platform difference a caller of
    ## the test seam has to respect, not an implementation detail.

  proc mapFd(fd: ShmFile; size: int): ShmBase =
    when defined(shmGSetScheduleHooks):
      if forcedNextMapBase != nil:
        let want = forcedNextMapBase
        forcedNextMapBase = nil
        return cast[ShmBase](mapShared(fd, size, want))
    cast[ShmBase](mapShared(fd, size))

  const ArenaGuardBytes = 8
    ## The arena bump pointer starts here rather than at 0, so an arena-relative
    ## offset of 0 is never handed out. Kept from the pre-generation layout: it
    ## costs one word and keeps the arena's first record at the same place.

  proc runIdSlotOff(gen: uint64): int {.inline.} =
    ## Which of the two runId slots the given generation reads. `reset` writes
    ## the OTHER one and then publishes the generation, so the identity flips
    ## atomically with the contents.
    ShOffRunIdSlots + int(gen and 1'u64) * RunIdSlotBytes

  proc writeRunIdSlot(base: ShmBase; gen: uint64; runId: string) =
    ## Stamp `runId` into the slot generation `gen` will select. The whole slot
    ## is zeroed first: a re-stamp must not leave a tail of the previous identity
    ## behind the new length, where a corrupt length word would expose it.
    let off = runIdSlotOff(gen)
    zeroMem(addr base[off], RunIdSlotBytes)
    let rn = min(runId.len, RunIdMaxBytes)
    if rn > 0: copyMem(addr base[off + RunIdSlotHdr], unsafeAddr runId[0], rn)
    storeU32Release(base, off, uint32(rn))

  proc initShardHeader(base: ShmBase; shardId, cap, arenaCap: int;
      boot: uint64; chainCount: uint64; fmtVersion: uint32; extraWords: int;
      generation = GenerationNone; runId = "") =
    ## `runId` and `generation` are the chain's identity and are meaningful only
    ## in shard0; a growth shard is appended by a PRODUCER, which does not own
    ## either, and leaves them zero.
    ##
    ## Note what is NOT written here: the arena bump pointer, the occupancy
    ## counter and the growth-failure counter are left at 0, which is
    ## `GenerationNone` and therefore reads as empty under EVERY live generation.
    ## That is what lets a growth shard appended in one generation be reused
    ## verbatim by the next one, and what makes `reset` O(1) instead of a walk
    ## over the chain.
    let slotsOff = slotsOffFor(extraWords)
    storeU32Relaxed(base, ShOffFlags, 0)
    storeU64Relaxed(base, ShOffCreatorBootId, boot)
    storeU64Relaxed(base, ShOffShardId, uint64(shardId))
    storeU64Relaxed(base, ShOffCapacity, uint64(cap))
    storeU64Relaxed(base, ShOffSlotsOff, uint64(slotsOff))
    storeU64Relaxed(base, ShOffArenaOff, uint64(alignUp(slotsOff + cap * SlotSize, 64)))
    storeU64Relaxed(base, ShOffArenaCap, uint64(arenaCap))
    storeU64Relaxed(base, ShOffArenaUsed, 0)   # un-stamped: rebases on first use
    storeU64Relaxed(base, ShOffOccupied, 0)
    storeU64Relaxed(base, ShOffChainCount, chainCount)
    storeU64Relaxed(base, ShOffGrowthFailed, 0)
    storeU64Relaxed(base, ShOffConsumerPid, 0)
    storeU64Relaxed(base, ShOffConsumerBoot, 0)
    storeU64Relaxed(base, ShOffConsumerAlive, 0)
    storeU64Relaxed(base, ShOffProducerOverflow, 0)
    storeU64Relaxed(base, ShOffProducerAttaches, 0)
    storeU64Relaxed(base, ShOffResetSeal, 0)
    zeroMem(addr base[ShOffRunIdSlots], 2 * RunIdSlotBytes)
    zeroMem(addr base[ShOffProducers], MaxRegisteredProducers * 8)
    if generation != GenerationNone:
      writeRunIdSlot(base, generation, runId)
    storeU64Relaxed(base, ShOffGeneration, generation)
    for i in 0 ..< extraWords:
      storeU64Relaxed(base, ShOffExtraControl + i * 8, 0)
    storeU32Release(base, ShOffFormatVersion, fmtVersion)
    # Publish magic LAST (release): an attacher that sees the magic also sees the
    # fully-initialised header + zeroed slots/arena.
    storeU64Release(base, ShOffMagic, ShmGSetMagic)

  proc headerGeneration(base: ShmBase): uint64 {.inline.} =
    ## The chain's CURRENT generation, from shard0's header. ACQUIRE, because it
    ## is the release-published commit point of `reset`: a reader that observes
    ## generation N also observes everything `reset` wrote before publishing it
    ## (the re-armed consumer-liveness token and the new runId slot).
    loadU64Acquire(base, ShOffGeneration)

  proc headerRunId(base: ShmBase): string =
    ## The chain's run identity out of a MAPPED header (shard0 is the
    ## authoritative one), from the slot the CURRENT generation selects.
    ## Bounds-checked: a length outside the slot reads as "no identity" rather
    ## than as arbitrary bytes.
    let off = runIdSlotOff(headerGeneration(base))
    let n = int(loadU32Acquire(base, off))
    if n <= 0 or n > RunIdMaxBytes: return ""
    result = newString(n)
    copyMem(addr result[0], addr base[off + RunIdSlotHdr], n)

  proc headerCheck(base: ShmBase; boot: uint64;
      fmtVersion: uint32): AttachFailure =
    ## WHY this header may not be used, in the order the reasons stop mattering.
    ##
    ## The layout-revision test comes first and is answered from the FROZEN part
    ## of the magic alone, so a shard written by any other revision of this
    ## library is reported as a VERSION SKEW (`afLayoutSkew`) rather than lumped
    ## in with "not a shard" or with a stale segment. Nothing beyond the magic is
    ## trusted before that test passes: by definition this build does not know
    ## where the other revision put its fields.
    let magic = loadU64Acquire(base, ShOffMagic)
    if magic == ShmGSetMagic:
      discard
    elif (magic and MagicRevisionMask) == ShmGSetMagicBase:
      return afLayoutSkew           # a real shm_gset shard, another revision
    else:
      return afNotAShard
    if loadU32Acquire(base, ShOffFormatVersion) != fmtVersion:
      return afKeyDisciplineSkew
    if loadU64Relaxed(base, ShOffCreatorBootId) != boot:
      return afWrongBoot
    afNone

  proc mapShardFromFd(fd: ShmFile; size: int; boot: uint64; fmtVersion: uint32;
      failure: var AttachFailure): ShardMap =
    let base = mapFd(fd, size)
    if base.isNil:
      failure = afMapFailed; return
    let why = headerCheck(base, boot, fmtVersion)
    if why != afNone:
      failure = why
      unmapShared(cast[pointer](base), size); return
    result.base = base
    result.size = size
    result.cap = int(loadU64Relaxed(base, ShOffCapacity))
    result.slotsOff = int(loadU64Relaxed(base, ShOffSlotsOff))
    result.arenaOff = int(loadU64Relaxed(base, ShOffArenaOff))
    result.arenaCap = int(loadU64Relaxed(base, ShOffArenaCap))

  proc shardFileAbsent(path: string): bool =
    ## True only when `path` is KNOWN not to exist. A probe that fails for any
    ## other reason (permissions, memory, I/O, a symlink loop) answers false:
    ## the file may be there, and a reader that treated "could not tell" as
    ## "retired" would skip a shard's elements without saying so.
    when defined(windows):
      not fileExists(path) and not dirExists(path)
    else:
      var st: Stat
      if stat(path.cstring, st) == 0: return false
      let e = errno
      e == ENOENT or e == ENOTDIR

  proc shardPath[K](s: ShmGSetT[K]; k: int): string =
    s.basePrefix & ".shard" & $k

  proc chainCount[K](s: var ShmGSetT[K]): int {.inline.} =
    int(loadU64Acquire(s.shards[0].base, ShOffChainCount))

  proc knownRetired[K](s: ShmGSetT[K]; k: int): bool {.inline.} =
    ## This handle has already established that shard `k` was retired (see
    ## `openShard`). Pure memory read: no syscall.
    k < s.shards.len and s.shards[k].retired

  proc noteShardAbsent[K](s: var ShmGSetT[K]; k, countBeforeProbe: int) =
    ## Record on the handle that `openShard` found shard `k`'s file KNOWN
    ## absent, and remember it as RETIRED when that absence is proof of
    ## retirement. See `openShard` for why the chain count read before the
    ## first probe is what decides.
    s.lastOpenAbsent = true
    s.failure = afMissing
    if k > 0 and k < countBeforeProbe:
      if k >= s.shards.len: s.shards.setLen(k + 1)
      s.shards[k].retired = true

  proc openShard[K](s: var ShmGSetT[K]; k: int; patient = true): bool =
    ## Map shard `k` into this process (idempotent). On the INSERT path (`patient`)
    ## it retries briefly to tolerate the window between a chain-count bump and
    ## the file appearing. READERS pass `patient = false`: a shard file may be
    ## legitimately absent once a flattener has retired it, and a reader must not
    ## spin on that. For a chain that never retires a shard (io-mon) the two are
    ## indistinguishable — every index below the discovered maximum exists.
    ##
    ## RETIRED INDICES COST NOTHING AFTER THE FIRST PROBE. A flattener retires
    ## a shard by unlinking its file, and the index stays below the chain count
    ## for the life of the chain. A handle that never mapped that shard (any
    ## process that attached after the flatten) would otherwise `stat` it on
    ## every walk, so every lookup would pay one syscall per retired shard and
    ## the cost would grow with each flatten. Instead the handle remembers,
    ## per index, that the file was found KNOWN absent (`ENOENT`/`ENOTDIR`, the
    ## `lastOpenAbsent = true` outcomes) and answers later calls for that index
    ## from memory: false, `lastOpenAbsent = true`, `afMissing`, no syscall.
    ##
    ## That is sound only where absence proves retirement, which is decided by
    ## the chain count read (acquire) BEFORE the first filesystem probe:
    ##
    ## * `k` below that count: a grower links a shard's file under its final
    ##   name before it bumps the count (`growNewest` -> `appendShardFile`,
    ##   then `bumpChainCountTo`), so the file existed by the time the count
    ##   passed `k`. Finding it absent now means it was unlinked — by
    ##   `retireShard`, or by a reaper removing the whole chain — and neither
    ##   is ever undone for this chain. Remembered.
    ## * `k` at or above that count: the file may simply not have been created
    ##   yet (the insert path's window between the bump it observed and the
    ##   file appearing, or an index `items` reached through the directory
    ##   scan). Such an index may appear later and is never remembered.
    ##
    ## A slow grower that read an old count could in principle re-link a fresh
    ## EMPTY file at an already-retired index (`appendShardFile` checks only
    ## that the name is free). No insert ever targets an index below
    ## `chainCount - 1`, and retirement requires the index to be below that,
    ## so such a file can hold no element, and treating the index as retired
    ## loses nothing.
    ##
    ## A failure that is NOT known absence — a present file that is truncated,
    ## refuses to open, fails the header check or will not map, or a probe that
    ## failed with `EACCES`/`EIO` — is never remembered: those conditions can
    ## clear, and `noteUnmappableShard` must keep counting each skip.
    ##
    ## The memo is only as precise as `shardFileAbsent`. Its Windows branch
    ## still reads any `GetFileAttributesW` failure (`ERROR_ACCESS_DENIED`,
    ## `ERROR_SHARING_VIOLATION`) as absence, so there a transient probe
    ## failure below the chain count is remembered as retired for the life of
    ## the handle instead of being re-probed on the next walk. Making
    ## `shardFileAbsent` tell those errors apart from `ERROR_FILE_NOT_FOUND` /
    ## `ERROR_PATH_NOT_FOUND` makes this memo sound on Windows too.
    ##
    ## The memo lives in the handle's `shards` entry for `k` (whose `base` stays
    ## nil), so it survives `reset` (a generation flip touches no shard file)
    ## and is dropped with the rest of the handle's state by `detach`.
    mixin keyFormatVersion
    if k < s.shards.len:
      if not s.shards[k].base.isNil: return true
      if s.shards[k].retired:
        s.lastOpenAbsent = true
        s.failure = afMissing
        return false
    let path = shardPath(s, k)
    # Read BEFORE any probe; see "retired indices" above. Shard 0 is never
    # retired (it carries the control block), and while it is being mapped
    # there is no count to read, so 0 here simply disables the memo.
    let countBeforeProbe =
      if k > 0 and s.shards.len > 0 and not s.shards[0].base.isNil: chainCount(s)
      else: 0
    # Every failure below leaves `lastOpenAbsent` saying whether the file is
    # KNOWN to be gone. It starts false, so a failure that does not establish
    # absence reads as "present": the direction that gets the skip counted.
    s.lastOpenAbsent = false
    var tries = 0
    while true:
      scheduleHook(spShardFileProbe)
      if not shardFileAbsent(path):
        var size = 0
        scheduleHook(spShardFileProbe)
        try: size = int(getFileSize(path))
        except CatchableError:
          # Retired between the probe and here, or present and unreadable.
          scheduleHook(spShardFileProbe)
          if shardFileAbsent(path): noteShardAbsent(s, k, countBeforeProbe)
          else: s.failure = afMissing
          return false
        if size <= ShardHeaderSize:
          s.failure = afTruncated; return false
        scheduleHook(spShardFileProbe)
        let fd = openReadWrite(path)
        if not fd.isValid:
          # Retired between the probe and the open (absent), or the open was
          # refused: a descriptor limit, permissions (present).
          scheduleHook(spShardFileProbe)
          if shardFileAbsent(path): noteShardAbsent(s, k, countBeforeProbe)
          else: s.failure = afMissing
          return false
        var why = afNone
        let sm = mapShardFromFd(fd, size, s.boot, keyFormatVersion(K), why)
        closeFile(fd)
        if sm.base.isNil:
          s.failure = why
          return false
        if k >= s.shards.len: s.shards.setLen(k + 1)
        s.shards[k] = sm
        return true
      if not patient:
        noteShardAbsent(s, k, countBeforeProbe); return false
      inc tries
      if tries > 10000:
        noteShardAbsent(s, k, countBeforeProbe); return false
      yieldThread()

  proc currentGeneration[K](s: var ShmGSetT[K]): uint64 {.inline.} =
    ## The chain's generation, re-read from shard0 at the START of every
    ## operation rather than cached on the handle.
    ##
    ## Re-reading is what makes an in-flight producer FAIL SAFE if the quiescence
    ## check is ever bypassed: a producer that read generation N and publishes
    ## its slot after the bump to N+1 stamps N, so its bytes land in the segment
    ## but are UNREACHABLE in N+1. The leak direction is "the old action's
    ## evidence is dropped", never "the old action's evidence is attributed to
    ## the new one" — the cardinal sin stays impossible even when the
    ## precondition is violated. It is defence in depth, not a substitute for the
    ## refusal: a producer that reads N+1 and inserts is still mis-attributed,
    ## which is why `reset` refuses while any producer is attached.
    if s.shards.len == 0 or s.shards[0].base.isNil: return GenerationNone
    headerGeneration(s.shards[0].base)

  proc bumpChainCountTo[K](s: var ShmGSetT[K]; target: int) =
    let b = s.shards[0].base
    var cur = loadU64Acquire(b, ShOffChainCount)
    while cur < uint64(target):
      scheduleHook(spBeforeChainBump)
      if casU64(b, ShOffChainCount, cur, uint64(target)): break

  proc isDrained(sm: ShardMap): bool {.inline.} =
    (loadU32Acquire(sm.base, ShOffFlags) and ShFlagDrained) != 0'u32

  # --- element compare over an arena record ---------------------------------

  proc entryMatches(K: typedesc; base: ShmBase; entry: uint64; ifp: uint64;
      blob: openArray[byte]): bool =
    ## The slot entry was acquire-loaded, so the release-published arena record
    ## it points at is fully visible (torn-key safe). Fast-reject on the stored
    ## IDENTITY fingerprint, then defer to the policy's `identityEq` over a
    ## zero-copy view of the stored bytes. The caller has already established
    ## that `entry` is live in the current generation.
    mixin identityEq
    let off = slotEntryOff(entry)
    if loadU64Acquire(base, off + ArenaRecFp) != ifp: return false
    let n = int(loadU32Acquire(base, off + ArenaRecLen))
    identityEq(K, base.toOpenArray(off + ArenaRecBytes, off + ArenaRecBytes + n - 1),
      blob)

  const ReserveStale = -2
    ## `reserveArena`: the bump pointer carries a NEWER generation than the
    ## insert read. The chain was recycled under the insert.

  proc staleWritersPossible(h0: ShmBase; gen: uint64): bool =
    ## Whether an insert counted under a generation older than `gen` may still
    ## reserve or write. Reads shard0's in-flight word and then its stale count,
    ## in that order: `raiseInFlight` adds a count to the stale word BEFORE it
    ## moves the in-flight word on, so the count is in one of the two whenever
    ## this looks.
    let w = loadU64Seq(h0, ShOffInsertsInFlight)
    let stamp = w shr SlotGenShift
    if stamp != 0'u64 and stamp < gen and (w and SlotOffMask) != 0'u64:
      return true
    loadU64Seq(h0, ShOffStaleInFlight) != 0'u64

  proc reserveArena(base: ShmBase; gen: uint64; recSize, arenaCap: int;
      h0: ShmBase): int =
    ## Lock-free, GENERATION-REBASING bump allocation. Returns the arena-relative
    ## offset, -1 when this shard's arena is exhausted for this generation, or
    ## `ReserveStale` when the chain was recycled after the insert read `gen`
    ## (the insert then writes nothing). `h0` is shard0's base.
    ##
    ## The bump pointer is `(generation shl 32) or usedBytes`, so the FIRST
    ## reserve of a new generation implicitly rebases it to the guard word: the
    ## previous generation's bytes stay resident but are unreachable (no slot
    ## referencing them is stamped with the current generation) and no one has to
    ## walk the chain to reclaim them. That is what makes `reset` O(1) rather
    ## than O(shards).
    ##
    ## `reset` does not wait for inserts in flight, so an insert that read the
    ## previous generation can still be running when the next generation's
    ## first reserve comes. Two rules keep its bytes out of the next
    ## generation's records:
    ##
    ## * it never reserves under a newer stamp: it returns `ReserveStale`.
    ##   Rebasing the pointer back to its own generation, as a plain rebase
    ##   would, hands it the bytes the newer generation has just reserved, and
    ##   its record would overwrite one of theirs;
    ## * a reserve that would rebase does not while such an insert may still be
    ##   running (`staleWritersPossible`). It continues from where the older
    ##   generation stopped, above every byte an older insert holds. The space
    ##   below is reclaimed by the first rebase after those inserts finish. An
    ##   insert whose process died in that window never finishes, so its chain
    ##   stops reclaiming arena space and grows instead (a pool retires a grown
    ##   chain when it is released).
    ##
    ## Both rules are applied again to the value each failed CAS returns, so an
    ## older insert's reserve and a newer one's are ordered by the bump pointer
    ## itself: whichever lands second sees the first.
    ##
    ## It is a CAS loop rather than the fetch-add it replaces because the rebase
    ## and the bump must be one atomic step; a fetch-add cannot conditionally
    ## reset its own base. Still lock-free: every failed CAS means some other
    ## producer's reserve succeeded.
    var cur = loadU64Acquire(base, ShOffArenaUsed)
    while true:
      let stamp = cur shr SlotGenShift
      if stamp > gen: return ReserveStale
      let used =
        if stamp == gen or (cur != 0'u64 and staleWritersPossible(h0, gen)):
          int(cur and SlotOffMask)
        else: 0
      let base0 = if used == 0: ArenaGuardBytes else: used
      if base0 + recSize > arenaCap: return -1
      let desired = packGenStamped(gen, uint64(base0 + recSize))
      scheduleHook(spBeforeArenaReserve)
      if casU64(base, ShOffArenaUsed, cur, desired): return base0
      # `cur` now holds the value that beat us; recompute against it.

  proc bumpGenStamped(base: ShmBase; off: int; gen, delta: uint64) =
    ## Add `delta` to a generation-stamped counter, rebasing from 0 if the
    ## counter was last written under an OLDER generation. A counter that
    ## already carries a NEWER one is left alone: the bump belongs to a
    ## generation that has been recycled (its caller read the generation
    ## before a `reset`), and rebasing would erase the newer generation's
    ## count.
    ##
    ## The value SATURATES at the field's maximum instead of wrapping. These
    ## counters are read as "zero or not", and a reader that keeps failing to
    ## map a shard bumps one on every walk: a wrap would read as zero again.
    var cur = loadU64Acquire(base, off)
    while true:
      if (cur shr SlotGenShift) > gen: return
      let v = genStampedValue(cur, gen)
      let nv = if delta >= SlotOffMask - v: SlotOffMask else: v + delta
      if (cur shr SlotGenShift) == gen and nv == v: return   # already saturated
      if casU64(base, off, cur, packGenStamped(gen, nv)): return

  # --- inserts in flight (the admission / drain handshake) -------------------
  #
  # `collectFinal` reads the union only after every insert that could still
  # change it has finished. Such an insert says it is running in shard0's
  # in-flight word (`ShOffInsertsInFlight`). Only the steps that WRITE are
  # counted, not the whole call: an insert raises the word when its probe has
  # found an empty slot, just before the arena reserve, and lowers it right
  # after the slot CAS, won or lost, or after a failed reserve. A probe that
  # finds the element already present writes nothing and never touches the
  # word, so duplicates (most inserts, for a dependency set) cost no shared
  # read-modify-write. A loss marker (`lossMarker`: saturation, a newest shard
  # that will not map) is counted the same way, so a drain waits for it and
  # `growthFailures` read after the drain includes it. Growth (mapping and
  # linking a new, empty shard) is not counted: it publishes no element.
  #
  # The word is GENERATION-STAMPED like the other counters, so `reset` need
  # not touch it and does not wait for it: the next generation reads it as
  # zero. An insert that read the previous generation may still be running
  # then, and it may still reserve and write (`reserveArena` keeps those
  # bytes out of the next generation's records). Its count is not lost: the
  # first raise under a newer generation MOVES the older count to the stale
  # word (`ShOffStaleInFlight`, not stamped), and a lower that finds its
  # generation's stamp gone lowers the stale word instead. The two words
  # together always count every insert between its raise and its lower.
  # A producer that dies between the two costs the generation it died in
  # (that generation's drain never sees its count fall) and leaves the stale
  # word raised for good: later drains do not wait for it, but arenas are no
  # longer rebased (`reserveArena`).
  #
  # The lower that takes the count to zero clears the whole word, stamp
  # included: zero reads "none in flight" under every generation (none is 0),
  # and a quiescent chain's header stays byte-for-byte what it was before the
  # word existed, apart from the layout revision, which the frozen on-disk
  # digests pin.
  #
  # Both are SEQ_CST CAS loops, the read-modify-write half of the admission
  # handshake (see `loadU64Seq`). Lock-free, allocation-free and on mapped
  # memory only, so `insertNoGrow` may call them from a signal handler.

  proc raiseInFlight(base: ShmBase; gen: uint64): bool {.inline.} =
    ## Count one insert in flight under `gen`. False, with nothing counted,
    ## when the word already carries a NEWER generation: the chain was
    ## recycled after this insert read `gen`, and the insert must write
    ## nothing (rebasing the word would also erase the newer count).
    var cur = loadU64Relaxed(base, ShOffInsertsInFlight)
    while true:
      let stamp = cur shr SlotGenShift
      if stamp > gen: return false
      var v = cur and SlotOffMask
      var moved = 0'u64
      if stamp != gen:
        # Inserts still counted under an OLDER generation: they read it before
        # a recycle and may still reserve or write. Their count goes to the
        # stale word first, so it is in one of the two at every instant
        # (`staleWritersPossible` reads this word, then that one), and comes
        # back off it if the move loses the CAS.
        moved = v
        v = 0'u64
        if moved != 0'u64: discard fetchAddU64(base, ShOffStaleInFlight, moved)
      if casU64Seq(base, ShOffInsertsInFlight, cur, packGenStamped(gen, v + 1)):
        return true
      if moved != 0'u64: fetchSubU64(base, ShOffStaleInFlight, moved)

  proc lowerInFlight(base: ShmBase; gen: uint64) {.inline.} =
    var cur = loadU64Relaxed(base, ShOffInsertsInFlight)
    while true:
      if (cur shr SlotGenShift) != gen:
        # This insert's count is in the stale word. The two words together
        # count every insert between its raise and its lower, and this word
        # never counts more inserts of its stamp's generation than are in
        # flight (each raise under the stamp adds one, each lower under it
        # takes one, a move empties it). So whatever is counted here belongs
        # to the stamp's generation, and an insert of another generation is
        # counted in the stale word, which is therefore at least 1.
        fetchSubU64(base, ShOffStaleInFlight, 1)
        return
      let v = cur and SlotOffMask
      let nv = if v <= 1'u64: 0'u64 else: packGenStamped(gen, v - 1)
      if casU64Seq(base, ShOffInsertsInFlight, cur, nv): return

  proc insertsInFlight(base: ShmBase; gen: uint64): uint64 {.inline.} =
    genStampedValue(loadU64Seq(base, ShOffInsertsInFlight), gen)

  proc admitted(base: ShmBase; gen: uint64; checked: bool): bool {.inline.} =
    ## The producer half of the admission handshake, for one write: raise the
    ## in-flight count under `gen` and, for an admission-checked insert, read
    ## the consumer-liveness token after it, both sequentially consistent.
    ## Returns false, with nothing left counted, when the insert may not write:
    ##
    ## * the chain was recycled after the insert read `gen` (the in-flight
    ##   word carries a newer generation). Checked or not;
    ## * a checked insert finds the token is not `gen`: 0 once the consumer
    ##   closed admission, a newer generation once the chain was recycled. The
    ##   refusal is counted under `gen` before the count is lowered, so a drain
    ##   that saw the raise sees the refusal too, and `collectFinal` reports the
    ##   union incomplete: the refused element may be missing from it.
    ##
    ## On true the caller writes and then lowers.
    scheduleHook(spBeforeInFlightRaise)
    if not raiseInFlight(base, gen): return false
    scheduleHook(spAfterInFlightRaise)
    if checked and loadU64Seq(base, ShOffConsumerAlive) != gen:
      bumpGenStamped(base, ShOffAdmissionRefused, gen, 1)
      lowerInFlight(base, gen)
      return false
    scheduleHook(spAfterAdmission)
    true

  proc noteRefused(base: ShmBase; gen: uint64) =
    ## Count an admission-checked insert that the pre-check refused (before its
    ## probe), inside an in-flight window like `admitted`'s, so a running drain
    ## waits for the count. Nothing when the chain was already recycled.
    if raiseInFlight(base, gen):
      bumpGenStamped(base, ShOffAdmissionRefused, gen, 1)
      lowerInFlight(base, gen)

  proc lossMarker(base: ShmBase; gen: uint64; checked: bool): bool =
    ## Bump the growth-failure counter for an element that will not reach the
    ## set, inside the in-flight window, so a drain that is running waits for
    ## the bump and `growthFailures` read after it includes the loss. Returns
    ## false, with nothing bumped, when the insert may not write (`admitted`):
    ## it is then refused, and counted as refused, not lost.
    if not admitted(base, gen, checked): return false
    bumpGenStamped(base, ShOffGrowthFailed, gen, 1)
    lowerInFlight(base, gen)
    true

  proc noteUnmappableShard[K](s: var ShmGSetT[K]; k: int) =
    ## A READER WALK calls this for a shard it is about to skip, immediately
    ## after `openShard` returned false for it. Two very different states
    ## produce that:
    ##
    ## * the file is ABSENT — a flattener retired it after copying its live
    ##   elements forward. Skipping it is right and loses nothing;
    ## * the file is PRESENT and this process could not map it — a descriptor
    ##   or address-space limit, permissions, or a file that fails the header
    ##   check. Its elements exist and this walk does not see them.
    ##
    ## The second is counted in the growth-failure counter, the one signal a
    ## consumer already consults before trusting the set: the walk's answer may
    ## be missing elements, and so may every decision this process derives
    ## from it (a liveness test before an insert, a completeness claim). It is
    ## SIGNALLED, never silent, exactly like an insert that could not land.
    ##
    ## Only a file KNOWN to be gone is the first state (`shardFileAbsent`). If
    ## the probe could not tell, the skip is counted.
    ##
    ## A present file at an index the chain count has not reached is not
    ## counted. An element only ever lands in shard `chainCount - 1` as its
    ## inserter observed it, so such a file — a grower's link whose count bump
    ## has not happened — holds nothing a walk could miss.
    ##
    ## No syscall is added: `openShard` already probed the file, and this reads
    ## the answer it left on the handle. The generation is re-read here, not
    ## taken from the walk's start, so the bump is stamped for the generation
    ## that is current when it lands.
    if s.lastOpenAbsent: return
    if s.shards.len == 0 or s.shards[0].base.isNil: return
    if k >= chainCount(s): return
    let gen = currentGeneration(s)
    if gen == GenerationNone: return
    bumpGenStamped(s.shards[0].base, ShOffGrowthFailed, gen, 1)

  type InsertShardResult = enum
    siInserted, siExists, siNeedGrow,
    siConsumerGone   ## refused (`admitted`), or recycled under the insert

  proc insertIntoShard(K: typedesc; sm: var ShardMap; blob: openArray[byte];
      keyHash, ifp, gen: uint64; h0: ShmBase;
      checked: bool): InsertShardResult =
    ## Probe the shard and claim a slot. `h0` is shard0's base, which holds the
    ## in-flight word and the liveness token; `checked` makes the claim
    ## admission-checked (`siConsumerGone` when the consumer has closed it).
    ## Any claim, checked or not, ends in `siConsumerGone` with nothing written
    ## when the chain was recycled after the insert read `gen`.
    let base = sm.base
    let cap = sm.cap
    let mask = uint64(cap - 1)
    var idx = int(keyHash and mask)   # HOME SLOT: derived from the PRIMARY KEY,
                                      # so every element sharing a primary key
                                      # starts (and therefore lands) in one run.
    var probes = 0
    while probes < cap:
      let slotOff = sm.slotsOff + idx * SlotSize
      var entry = loadU64Acquire(base, slotOff)
      if (entry shr SlotGenShift) > gen:
        return siConsumerGone        # a newer generation: recycled under us
      if not slotIsLive(entry, gen):
        # Empty for THIS generation — never written, or written by a previous
        # one and therefore unreachable. Reserve arena, write the record fully,
        # THEN publish via a single release CAS (the sole shared mutation — an
        # idempotent slot-claim). The CAS expects the exact stale value observed,
        # so a stale slot is recycled in place with no extra step and two racing
        # producers still have exactly one winner.
        #
        # From here to the slot CAS the insert WRITES, so it is counted in
        # flight, and a checked insert reads the liveness token after the raise
        # (see `admitted`). This runs again for every empty slot the probe
        # reaches after a lost CAS.
        if not admitted(h0, gen, checked): return siConsumerGone
        let recSize = alignUp(ArenaRecHdr + blob.len, 8)
        let aoff = reserveArena(base, gen, recSize, sm.arenaCap, h0)
        if aoff < 0:
          lowerInFlight(h0, gen)
          # Recycled under this insert: write nothing. Otherwise the arena is
          # exhausted -> shard, never drop.
          return (if aoff == ReserveStale: siConsumerGone else: siNeedGrow)
        scheduleHook(spAfterArenaReserve)
        let absOff = sm.arenaOff + aoff
        storeU64Relaxed(base, absOff + ArenaRecFp, ifp)
        storeU32Relaxed(base, absOff + ArenaRecLen, uint32(blob.len))
        if blob.len > 0:
          copyMem(addr base[absOff + ArenaRecBytes], unsafeAddr blob[0], blob.len)
        scheduleHook(spBeforeArenaPublish)
        var expected = entry
        scheduleHook(spBeforeSlotCas)
        var won = casU64(base, slotOff, expected, packSlotEntry(gen, absOff))
        while not won and (expected shr SlotGenShift) < gen:
          # The slot changed under us and is still empty for this generation:
          # an insert that read an OLDER generation before a recycle claimed
          # it (`reserveArena` keeps its bytes apart). Its claim is invisible
          # here, so take the slot from it rather than probe on: an element
          # placed past a slot that reads as empty is past the end of its
          # probe run, and lookups (`contains`, `withPrimaryKey`) stop there.
          won = casU64(base, slotOff, expected, packSlotEntry(gen, absOff))
        scheduleHook(spAfterSlotCas)
        if won:
          bumpGenStamped(base, ShOffOccupied, gen, 1)
          lowerInFlight(h0, gen)
          return siInserted
        lowerInFlight(h0, gen)       # lost: nothing of ours was published
        if (expected shr SlotGenShift) > gen:
          return siConsumerGone      # a newer generation: recycled under us
        # Lost the slot to a racer of this generation; `expected` holds the
        # winner's entry. If it is our element, we are a duplicate (our arena
        # bytes are wasted — bounded, reclaimed by the next generation).
        entry = expected
        if entryMatches(K, base, entry, ifp, blob):
          return siExists
        idx = (idx + 1) and int(mask); inc probes; continue
      else:
        if entryMatches(K, base, entry, ifp, blob): return siExists
        idx = (idx + 1) and int(mask); inc probes; continue
    siNeedGrow                       # table full -> shard, never drop

  proc shouldGrow(sm: ShardMap; gen: uint64): bool {.inline.} =
    let occ = genStampedValue(loadU64Relaxed(sm.base, ShOffOccupied), gen)
    occ * uint64(LoadDen) >= uint64(sm.cap * LoadNum)

  proc lockChain*(path0: string): ShmFile =
    ## Take the CHAIN LOCK of the chain anchored at `path0`, blocking: an
    ## exclusive advisory lock (`flock`; `LockFileEx` on Win32) on a descriptor
    ## of shard0 opened for the purpose. Linking a shard and retiring the chain
    ## each hold it, so the two are serialized; both hold it for a few syscalls
    ## only. The lock dies with the descriptor, so a holder that is killed
    ## releases it. Returns `InvalidShmFile` when the anchor cannot be opened
    ## (it is gone: the chain was retired or reaped) or the lock fails; release
    ## with `unlockChain`, which accepts that value.
    result = openReadOnly(path0)
    if result.isValid and not lockChainExclusive(result):
      closeFile(result)
      result = InvalidShmFile

  proc unlockChain*(f: ShmFile) =
    ## Release and close what `lockChain` returned.
    if f.isValid:
      unlockChainExclusive(f)
      closeFile(f)

  proc chainRetired*[K](s: ShmGSetT[K]): bool =
    ## Whether shard0 carries `ShFlagChainRetired`. False when not mapped.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil:
      return false
    (loadU32Acquire(s.shards[0].base, ShOffFlags) and ShFlagChainRetired) !=
      0'u32

  proc markChainRetired*[K](s: var ShmGSetT[K]) =
    ## Set `ShFlagChainRetired` on shard0. The caller holds the chain lock and
    ## unlinks the chain's files before releasing it.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return
    let b = s.shards[0].base
    var cur = loadU32Acquire(b, ShOffFlags)
    while (cur and ShFlagChainRetired) == 0'u32:
      if casU32(b, ShOffFlags, cur, cur or ShFlagChainRetired): return

  # Process-global tmp uniquifier. A per-`ShmGSet` counter is NOT enough: two
  # producer THREADS in the same process share `currentPid()` and both start their
  # own `tmpCtr` at 1, so they would forge the SAME `.shardtmp.<pid>.1` name and
  # the `O_EXCL` loser's `EEXIST` would be misreported as a growth failure
  # (SIGNALLED saturation) even though growth succeeded. An atomic process-global
  # sequence makes every temp name unique across threads.
  var gShardTmpSeq: uint64

  # Process-global chain uniquifier (the `chainSeq` component of an anchor
  # name). Atomic for the same reason as `gShardTmpSeq`: two host THREADS in one
  # process would otherwise forge the same anchor name.
  var gChainSeq: uint64

  proc appendShardFile[K](s: var ShmGSetT[K]; newIndex, newCap,
      newArenaCap: int): bool =
    ## Create shard `newIndex` if absent, publishing it fully-initialised under
    ## its final name via an EXCLUSIVE `link` (double-grow arbitration: the loser
    ## gets EEXIST, discards its temp — never a leaked shard file). Returns true
    ## if the final shard file exists afterwards.
    mixin keyFormatVersion, extraControlWords
    let finalPath = shardPath(s, newIndex)
    if fileExists(finalPath): return true
    let extraWords = extraControlWords(K)
    let size = shardFileSize(newCap, newArenaCap, extraWords)
    if uint64(size) >= MaxShardBytes:
      # An in-shard arena offset must fit the low half of a slot entry. Growing
      # past the cap would silently truncate every offset in the new shard, so
      # growth FAILS here instead — the SIGNALLED saturation path (LF: never a
      # silent drop, and `growthFailures > 0` grades the edge `mcIncomplete`).
      return false
    # The chain's byte budget (`ShOffChainBudget`), set by the owner: a shard
    # that would take the chain's total past it is refused the same way. The
    # existing shards are summed from their files; growth is rare, so a
    # `stat` per shard here costs nothing on the insert path.
    let budget = loadU64Relaxed(s.shards[0].base, ShOffChainBudget)
    if budget > 0:
      var total = uint64(size)
      for i in 0 ..< newIndex:
        try: total += uint64(getFileSize(shardPath(s, i)))
        except OSError: discard
      if total > budget:
        return false
    var tfd = InvalidShmFile
    var tmp: string
    var attempts = 0
    while true:
      let uniq = atomicAddFetch(addr gShardTmpSeq, 1'u64, ATOMIC_SEQ_CST)
      tmp = s.basePrefix & ".shardtmp." & $currentPid() & "." & $uniq
      tfd = openNewExclusive(tmp)
      if tfd.isValid: break
      # A colliding temp NAME (a sibling producer thread in this same process, or
      # a stale leftover from a crashed same-pid run) must NOT be reported as a
      # growth failure — pick a fresh name and retry. Any other error is real.
      if not lastOpenFailedBecauseItExists(): return false
      inc attempts
      if attempts > 4096: return false
    if not setFileSize(tfd, size):
      closeFile(tfd); unlinkPath(tmp); return false
    let base = mapFd(tfd, size)
    if base.isNil:
      closeFile(tfd); unlinkPath(tmp); return false
    initShardHeader(base, newIndex, newCap, newArenaCap, s.boot, 0,
      keyFormatVersion(K), extraWords)
    unmapShared(cast[pointer](base), size)
    closeFile(tfd)
    scheduleHook(spBeforeShardLink)
    # The link is serialized with retirement under the chain lock, and the
    # chain is re-read as not retired INSIDE it. A check before the lock is not
    # enough: this producer can be descheduled between the check and the link
    # while the owner retires the chain and unlinks its files, and a shard
    # linked after that walk is a file no one removes (the reaper skips a chain
    # whose owner is alive). Under the lock, either retirement's unlink runs
    # after this link and removes the new shard with the rest, or this
    # producer sees the mark (or the anchor already gone) and links nothing.
    # `lockChain`, with the seam between its open and its lock: a grower that
    # opened the anchor before a retirement unlinked it still locks that
    # inode, and only the mark tells it the chain is retired.
    var lk = openReadOnly(s.path0)
    scheduleHook(spChainLockOpened)
    if lk.isValid and not lockChainExclusive(lk):
      closeFile(lk)
      lk = InvalidShmFile
    if not lk.isValid or s.chainRetired:
      unlockChain(lk)
      unlinkPath(tmp)
      return false
    scheduleHook(spChainLockedBeforeLink)
    let linked = linkExclusive(tmp, finalPath)
    unlockChain(lk)
    scheduleHook(spAfterShardLink)
    unlinkPath(tmp)       # drop the temp name either way
    if linked: return true
    return fileExists(finalPath)      # a racer created it first (EEXIST)

  proc growNewest[K](s: var ShmGSetT[K]; expectedN: int; full: ShardMap;
      gen: uint64): bool =
    ## Append a new, larger shard at index `expectedN` (or observe that someone
    ## else already did). Returns false only when growth itself fails (OOM, or
    ## the `MaxShardBytes` cap) — the SIGNALLED saturation case. The caller
    ## signals it: `lossMarker` when an element is lost with it, a plain bump
    ## when none is.
    if chainCount(s) > expectedN: return true    # already grew
    let newCap = full.cap * GrowthFactor
    let newArenaCap = full.arenaCap * GrowthFactor
    if not appendShardFile(s, expectedN, newCap, newArenaCap):
      return false
    bumpChainCountTo(s, expectedN + 1)
    return true

  # --- public API -----------------------------------------------------------

  proc shardBasePrefix*(dir, appId: string;
      chainSeq, boot, ownerPid: uint64): string =
    ## The chain's base name; `shard{K}` is appended per shard. Encodes ONLY
    ## what the reaper needs — `dir/{appId}~{chainSeq}.{boot}.{pid}`: the appId
    ## scopes it (one app never reaps another's segments) and boot + owner pid
    ## let it judge staleness (README "The reaper").
    ##
    ## `chainSeq` is an OPAQUE per-owner uniquifier, not an identity: it exists
    ## only so one process can own several chains at once without them colliding
    ## on disk. The run identity lives in shard0's header — see `runId`.
    ##
    ## The component layout is deliberately the same SHAPE as the revision-1
    ## `{appId}~{runId}.{boot}.{pid}`, so the reaper's `rsplit('.', 2)` finds
    ## boot and pid in the same positions for a legacy chain as for a current
    ## one and a legacy chain is still collected rather than skipped.
    dir / (appId & AppIdSep & $chainSeq & "." & $boot & "." & $ownerPid)

  proc createSetT*[K](dir, appId, runId: string; keyPolicy: typedesc[K];
      shard0Cap = 1024; shard0ArenaCap = 256 * 1024;
      chainBudgetBytes = 0'u64): ShmGSetT[K] =
    ## `chainBudgetBytes` bounds the total size of the chain's shard files
    ## (0 = no budget): growth that would pass it is a signalled saturation,
    ## in whichever process grows the chain.
    ##
    ## CONSUMER/owner side: create shard0 (the well-known anchor) under key
    ## discipline `K` and register this process as the live consumer. Pass
    ## `path0` to producers via `REPRO_MONITOR_DEP_SHM`. `appId` tags the chain
    ## so only THIS app's reaper considers it (see `reapStaleSegments`); it must
    ## satisfy `validAppId`. `shard0Cap` MUST be a power of two.
    ##
    ## `runId` is the chain's identity and is written into shard0's HEADER, not
    ## into any file name (see `shardBasePrefix`). It must satisfy `validRunId`;
    ## it is otherwise unconstrained, and two chains of one app may share a runId
    ## without colliding on disk.
    mixin keyFormatVersion, extraControlWords
    result.available = false
    result.isConsumer = true
    result.producerSlot = -2
    result.producerPid = 0
    result.failure = afMissing
    result.dir = dir
    result.boot = bootId()
    if not validAppId(appId): return
    if not validRunId(runId): return
    if shard0Cap <= 0 or (shard0Cap and (shard0Cap - 1)) != 0: return
    try:
      if dir.len > 0: createDir(dir)
    except CatchableError: return
    # Claim an unused chain name. `chainSeq` carries no identity — it only keeps
    # the chains of one owner distinct, which the name no longer gets for free
    # from the runId. The `fileExists` retry also covers pid REUSE across a
    # crashed run on the same boot: previously an identically-named leftover was
    # silently overwritten by the rename below, taking its unreaped shards > 0
    # with it.
    var attempts = 0
    while true:
      let seqNo = atomicAddFetch(addr gChainSeq, 1'u64, ATOMIC_SEQ_CST)
      result.basePrefix = shardBasePrefix(dir, appId, seqNo, result.boot,
        currentPid())
      result.path0 = result.basePrefix & ".shard0"
      if not fileExists(result.path0): break
      inc attempts
      if attempts > 4096: return
    # Create shard0 via temp + atomic rename (a concurrent attacher never sees a
    # half-initialised file), with chainCount = 1.
    let extraWords = extraControlWords(K)
    let size = shardFileSize(shard0Cap, shard0ArenaCap, extraWords)
    if uint64(size) >= MaxShardBytes: return   # see `appendShardFile`
    inc result.tmpCtr
    let tmp = result.path0 & ".tmp." & $currentPid()
    let tfd = openNewExclusive(tmp)
    if not tfd.isValid: return
    if not setFileSize(tfd, size):
      closeFile(tfd); unlinkPath(tmp); return
    let base = mapFd(tfd, size)
    if base.isNil:
      closeFile(tfd); unlinkPath(tmp); return
    # Generation 1 is the first live generation (0 is `GenerationNone`, the
    # value every un-stamped word already holds).
    initShardHeader(base, 0, shard0Cap, shard0ArenaCap, result.boot, 1,
      keyFormatVersion(K), extraWords, 1'u64, runId)
    unmapShared(cast[pointer](base), size)
    closeFile(tfd)
    try: moveFile(tmp, result.path0)
    except OSError:
      unlinkPath(tmp); return
    if not openShard(result, 0): return
    # Register consumer liveness (LF-4 / reaper).
    storeU64Relaxed(result.shards[0].base, ShOffConsumerBoot, result.boot)
    storeU64Relaxed(result.shards[0].base, ShOffConsumerPid, currentPid())
    # Before liveness is published, so no producer can attach and grow the
    # chain without seeing it.
    storeU64Relaxed(result.shards[0].base, ShOffChainBudget, chainBudgetBytes)
    # The token holds the generation it admits: 1, the first.
    storeU64Release(result.shards[0].base, ShOffConsumerAlive, 1'u64)
    result.failure = afNone
    result.available = true

  proc createSet*(dir, appId, runId: string; shard0Cap = 1024;
      shard0ArenaCap = 256 * 1024; chainBudgetBytes = 0'u64): ShmGSet =
    ## `createSetT` at the default key discipline (key ≡ element) — io-mon's
    ## entry point, unchanged.
    createSetT(dir, appId, runId, IdentityKey, shard0Cap, shard0ArenaCap,
      chainBudgetBytes)

  # --- producer registry (the quiescence evidence `reset` needs) -------------
  #
  # `reset` is sound ONLY if no producer can be mid-insert, and the natural
  # quiescence point ("the monitored tree exited") is exactly the thing the
  # orphaned-descendant incident (README "Design background") showed cannot be
  # assumed: a detached descendant outlived its root and kept producing. So the
  # chain carries its own evidence — every producer records its pid in shard0's
  # registry on attach and clears it on detach, and `reset` refuses while any
  # registered pid is still ALIVE.
  #
  # A producer that dies without detaching leaves a dead pid behind; that is
  # reclaimed (CAS to 0) by whoever next scans, so a crash does not make the
  # chain permanently unrecyclable. Pid REUSE can only make the scan see a live
  # pid that is not really a producer, i.e. it can only cause a spurious
  # REFUSAL — the conservative direction.
  #
  # The registry is bounded (`MaxRegisteredProducers`). A producer that finds it
  # full still attaches — never fail a producer for a bookkeeping reason — but
  # counts itself in `ShOffProducerOverflow`, and `reset` refuses while that is
  # nonzero. Refusing costs the recycling optimisation; it never costs
  # correctness.

  proc pidAlive(pid: uint64): bool =
    ## "is this pid still running?" — `kill(pid, 0)` on POSIX,
    ## `OpenProcess` + a zero-timeout wait on Win32. Both report a pid we may not
    ## SIGNAL or OPEN as ALIVE, so the reaper can only ever refuse to collect,
    ## never collect a live run. See `processAlive`.
    processAlive(pid)

  proc reclaimDeadProducers(base: ShmBase) =
    ## CAS-clear registry entries whose pid is gone. Called only when the table
    ## looks full, so the ordinary attach path stays a short scan.
    for i in 0 ..< MaxRegisteredProducers:
      let off = ShOffProducers + i * 8
      var pid = loadU64Acquire(base, off)
      if pid == 0'u64 or pidAlive(pid): continue
      scheduleHook(spBeforeDeadProducerClear)
      discard casU64(base, off, pid, 0'u64)

  proc registerProducer(base: ShmBase): int =
    ## Claim a registry entry for this process. Returns the index, or -1 when the
    ## registry is full (the caller is then counted in the overflow word).
    ## The claim is SEQ_CST — see `loadU64Seq` and `reset`.
    let me = currentPid()
    let start = int(me mod uint64(MaxRegisteredProducers))
    for attempt in 0 .. 1:
      for i in 0 ..< MaxRegisteredProducers:
        let idx = (start + i) mod MaxRegisteredProducers
        let off = ShOffProducers + idx * 8
        var expected = 0'u64
        if casU64Seq(base, off, expected, me): return idx
      if attempt == 0: reclaimDeadProducers(base)
    discard fetchAddU64(base, ShOffProducerOverflow, 1)
    -1

  proc unregisterProducer(base: ShmBase; slot: int; ownerPid: uint64) =
    ## Release a registry entry, but ONLY this process's own.
    ##
    ## FORK SAFETY, and it is not theoretical: io-mon's shim installs an atfork
    ## handler (`discardDepQueueAfterFork`) that detaches the inherited producer
    ## in the CHILD and re-attaches under the child's own pid. The child's handle
    ## is a copy of the parent's, so it names the PARENT's registry slot; an
    ## unconditional clear there would deregister a parent that is still alive
    ## and producing, and `reset` would then see a quiescent chain that is not
    ## quiescent — the cardinal sin, arrived at through the very mechanism that
    ## exists to make forking safe. Comparing `ownerPid` against the caller's pid
    ## makes the release a no-op in the child, which then registers itself.
    let me = currentPid()
    if ownerPid != me: return                 # an inherited handle: not ours
    if slot >= 0 and slot < MaxRegisteredProducers:
      var expected = ownerPid
      discard casU64(base, ShOffProducers + slot * 8, expected, 0'u64)
    elif slot == -1:
      var cur = loadU64Acquire(base, ShOffProducerOverflow)
      while cur > 0'u64:
        if casU64(base, ShOffProducerOverflow, cur, cur - 1): break

  proc liveProducerCounts(base: ShmBase;
      reclaim: bool): tuple[tracked, untracked: int] =
    ## Producers that could still be mid-insert, split by whether the chain
    ## KNOWS about them:
    ##
    ## - `tracked`   — registry entries whose pid is alive. Transient: they go
    ##   away when those processes exit, so a refusal on this count clears.
    ## - `untracked` — producers that attached when the registry was full. The
    ##   chain never learned their pids, so if one of them DIES without
    ##   detaching this count never falls again and the chain can never be
    ##   recycled. Refusing is still the right answer (it costs the optimisation,
    ##   never correctness), but it is a different situation from a busy chain
    ##   and `reset` reports it as one (`rsProducersUntracked`) rather than
    ##   letting a chain quietly stop recycling forever.
    ##
    ## Dead tracked entries are reclaimed on the way through when `reclaim` is
    ## set, so an ordinary producer crash does not wedge recycling at all.
    ##
    ## The registry loads are SEQ_CST so that this scan, paired with the seal
    ## store that precedes it in `reset`, cannot miss a concurrent registration
    ## that also missed the seal — see `loadU64Seq`.
    result.untracked = int(loadU64Acquire(base, ShOffProducerOverflow))
    for i in 0 ..< MaxRegisteredProducers:
      let off = ShOffProducers + i * 8
      var pid = loadU64Seq(base, off)
      if pid == 0'u64: continue
      if pidAlive(pid):
        inc result.tracked
      elif reclaim:
        discard casU64(base, off, pid, 0'u64)

  proc liveProducerCount(base: ShmBase; reclaim: bool): int =
    let c = liveProducerCounts(base, reclaim)
    c.tracked + c.untracked

  const AttachSealSpins = 4096
    ## How long an attach waits out an in-progress reset before giving up. A
    ## reset is a handful of stores, so the wait is microseconds; the bound
    ## exists only so a host that DIED mid-reset (leaving the seal set) cannot
    ## hang every producer forever.

  proc attachSetT*[K](path0: string; keyPolicy: typedesc[K]): ShmGSetT[K] =
    ## PRODUCER side: attach to a consumer-created chain via shard0's path.
    ## Returns an unavailable set (LF-2: caller fails fast, never spills) when
    ## the file is missing / wrong / stale (boot guard), when the chain was
    ## written under a DIFFERENT key discipline, or when it was written under a
    ## different HEADER LAYOUT REVISION. Those are not the same fault and are no
    ## longer reported as if they were: `attachFailure` names which one it was,
    ## and `afLayoutSkew` in particular is a build/deploy error rather than a
    ## runtime condition.
    ##
    ## A successful attach REGISTERS this process in shard0's producer registry,
    ## which is the evidence `reset` uses to refuse recycling while a producer
    ## could be mid-insert. `detach` deregisters. See the registry comment above.
    result.available = false
    result.isConsumer = false
    result.producerSlot = -2
    result.producerPid = 0
    result.failure = afBadPath
    if not path0.endsWith(".shard0"): return
    result.failure = afMissing
    result.path0 = path0
    result.basePrefix = path0[0 ..< path0.len - ".shard0".len]
    result.dir = parentDir(path0)
    result.boot = bootId()
    if not openShard(result, 0): return
    let b = result.shards[0].base
    # REGISTER, THEN RE-CHECK THE SEAL. This is the second half of the
    # store-buffer handshake described on `loadU64Seq`: `reset` stores the seal
    # and then scans the registry, so between the two of us at least one side
    # sees the other. Either reset's scan observes this registration and refuses
    # to recycle, or this load observes the seal and backs the attach out. The
    # outcome "reset believes the chain is quiescent while a producer believes
    # it attached cleanly" — which would put this producer's bytes into the NEXT
    # action's set — is the one both orderings forbid.
    #
    # Backing out is the conservative direction: a producer that shows up in the
    # microseconds a reset takes belongs to the action that just ENDED, and its
    # evidence has already been read. It waits first (`AttachSealSpins`), so a
    # producer of the NEXT action that raced the reset attaches to the new
    # generation rather than losing its evidence.
    var spins = 0
    while true:
      if loadU64Seq(b, ShOffResetSeal) == 0'u64:
        let slot = registerProducer(b)
        if loadU64Seq(b, ShOffResetSeal) == 0'u64:
          result.producerSlot = slot
          result.producerPid = currentPid()
          break
        unregisterProducer(b, slot, currentPid())
      inc spins
      if spins > AttachSealSpins:
        result.failure = afRecycling
        result.shards[0].base = nil
        unmapShared(cast[pointer](b), result.shards[0].size)
        result.shards.setLen(0)
        return
      yieldThread()
    bumpGenStamped(b, ShOffProducerAttaches, headerGeneration(b), 1)
    result.noGrowShard0 = result.shards[0]
    atomicStoreN(addr result.noGrowReady, true, ATOMIC_RELEASE)
    result.failure = afNone
    result.available = true

  proc attachSet*(path0: string): ShmGSet =
    ## `attachSetT` at the default key discipline — io-mon's entry point,
    ## unchanged.
    attachSetT(path0, IdentityKey)

  proc attachFailure*[K](s: ShmGSetT[K]): AttachFailure =
    ## WHY this view is unavailable — `afNone` when it is not. See
    ## `AttachFailure`; `afLayoutSkew` is the version-skew diagnostic.
    if s.available: afNone else: s.failure

  proc detach*[K](s: var ShmGSetT[K]) =
    # First, so an `insertNoGrow` from a signal handler that interrupts this
    # detach finds the view unavailable instead of an unmapped shard.
    atomicStoreN(addr s.noGrowReady, false, ATOMIC_RELEASE)
    if s.producerSlot != -2 and s.shards.len > 0 and not s.shards[0].base.isNil:
      unregisterProducer(s.shards[0].base, s.producerSlot, s.producerPid)
    s.producerSlot = -2
    s.producerPid = 0
    for sm in s.shards.mitems:
      if not sm.base.isNil:
        unmapShared(cast[pointer](sm.base), sm.size)
        sm.base = nil
    s.shards.setLen(0)
    s.available = false

  proc elementKeyHash*[K](s: ShmGSetT[K]; blob: openArray[byte]): uint64 =
    ## The primary-key hash the structure would use to place `blob`. Exposed so a
    ## consumer (and the property suite) can assert coherence between an
    ## element's placement and a key lookup.
    mixin primaryKeySpan, hashKey
    let span = primaryKeySpan(K, blob)
    hashKey(K, blob.toOpenArray(span.a, span.b))

  proc insertAt[K](s: var ShmGSetT[K]; blob: openArray[byte]; gen: uint64;
      checked: bool; gone: var bool): InsertStatus =
    ## The body of `insert` and `insertIfConsumerAlive`, under the generation
    ## its caller read once. Every write it makes is counted in flight
    ## (`admitted`); with `checked` each count is followed by a read of the
    ## liveness token, and a gone consumer ends the call with `gone` set and
    ## `isUnavailable`, nothing published.
    mixin primaryKeySpan, hashKey, identityFp
    let h0 = s.shards[0].base
    let span = primaryKeySpan(K, blob)
    let keyHash = hashKey(K, blob.toOpenArray(span.a, span.b))
    let ifp = identityFp(K, blob, keyHash)
    while true:
      let n = chainCount(s)
      let newestIdx = n - 1
      if not openShard(s, newestIdx):
        # The newest shard exists in the chain count but will not map: a
        # foreign file won growth's exclusive link (another boot's leftover, a
        # layout skew, a truncated file), or this process cannot map it. The
        # element does not reach the set, so this is the same SIGNALLED
        # saturation as a failed growth — counted, never silent. Without the
        # bump a consumer would keep honouring completeness claims for a set
        # that is missing every element inserted from here on.
        if not lossMarker(h0, gen, checked):
          gone = true
          return isUnavailable
        return isSaturated
      if newestIdx > 0 and s.shards[newestIdx].isDrained:
        # Readers skip a drained shard, so an element placed here would be
        # published and never seen. `markShardDrained` refuses the insert
        # target, so the chain is damaged: a flattener without that refusal
        # drained this shard, or growth adopted a drained shard another chain
        # left at this name. Elements already in the shard are invisible and
        # this call cannot bring them back, so the damage is SIGNALLED in the
        # growth-failure counter, as a failed growth is. Then move past the
        # shard: grow (or adopt the shard a stopped grower already linked at
        # the next name) and retry there, so later elements are seen.
        #
        # This is a check before the slot claim, not a guarantee about it. An
        # insert that read the count, and then lost the processor while the
        # chain grew and a flattener drained this shard, still places its
        # element here. See `markShardDrained`.
        #
        # The damage predates this call, so it is signalled whether or not the
        # consumer is still admitting (counted in flight, never refused).
        discard lossMarker(h0, gen, checked = false)
        if not growNewest(s, n, s.shards[newestIdx], gen):
          if not lossMarker(h0, gen, checked):
            gone = true
            return isUnavailable
          return isSaturated
        continue
      case insertIntoShard(K, s.shards[newestIdx], blob, keyHash, ifp, gen,
          h0, checked)
      of siInserted:
        if shouldGrow(s.shards[newestIdx], gen) and chainCount(s) == n:
          # Proactive growth for the NEXT inserts: this element is already
          # published, so a failure loses nothing and is counted plainly.
          if not growNewest(s, n, s.shards[newestIdx], gen):
            bumpGenStamped(h0, ShOffGrowthFailed, gen, 1)
        return isInserted
      of siExists:
        return isExists
      of siConsumerGone:
        gone = true
        return isUnavailable
      of siNeedGrow:
        if not growNewest(s, n, s.shards[newestIdx], gen):
          if not lossMarker(h0, gen, checked):
            gone = true
            return isUnavailable
          return isSaturated
        # loop: retry into the (now) newest shard — never drop. The retry's
        # claim is counted, and a checked one reads the token, again.

  proc insert*[K](s: var ShmGSetT[K]; blob: openArray[byte]): InsertStatus =
    ## Idempotent multi-producer insert. Re-observing an element is a no-op
    ## (`isExists`) — the structure is bounded by DISTINCT elements, not events,
    ## so backpressure never arises. A full shard/arena GROWS (never drops); only
    ## a growth failure (OOM, the shard-size cap) or a newest shard that will
    ## not map returns `isSaturated`, and each bumps the growth-failure counter
    ## first (SIGNALLED, never silent).
    ##
    ## Placement is by PRIMARY KEY (`primaryKeySpan` + `hashKey`); dedup is by
    ## IDENTITY (`identityFp` + `identityEq`). No heap allocation on this path.
    ##
    ## The probe is confined to the NEWEST shard, meaning the one the chain
    ## count names (`insertShardIndex`). If that shard is drained the chain is
    ## damaged: the call counts a growth failure and grows past it rather than
    ## publish where readers do not look. An element already present in
    ## an older shard may be claimed again here, which is the harmless cross-shard
    ## duplicate the union folds. A consumer that wants the chain-wide
    ## "already present?" answer (e.g. to skip an insert entirely) reads it with
    ## `withPrimaryKey` first — a pure read over mapped memory.
    ##
    ## Every insert that starts after `collectFinal` closed admission fails
    ## (README "The final union"), this one included: it is admission-checked
    ## exactly as `insertIfConsumerAlive` is (an acquire read of the liveness
    ## token before the probe, and a sequentially consistent read after each
    ## in-flight raise), and a refusal returns `isUnavailable` with nothing
    ## published. `insertIfConsumerAlive` is the same insert that also says
    ## why it was refused. Without the check, a producer whose view the
    ## registry does not show (a forked child inserting through the handle it
    ## inherited) could publish behind a final union that reports itself
    ## complete. The check costs one acquire load per call and one
    ## sequentially consistent load per write step; see `admitted`.
    ##
    ## The steps that write (a slot claim, a loss marker) are counted in
    ## flight, so `collectFinal` waits for one that is running; a duplicate,
    ## which writes nothing, is not counted.
    ##
    ## The generation is read once, at the start. If the chain is recycled
    ## (`reset`) before the call writes, the call writes nothing and returns
    ## `isUnavailable`: its element belongs to the action that has finished,
    ## not to the next one.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil:
      return isUnavailable
    # ONE generation read per insert, used for the stamp, the emptiness test,
    # the in-flight count and every counter this call touches — see
    # `currentGeneration` for why it is re-read here rather than cached on the
    # handle.
    let gen = currentGeneration(s)
    if gen == GenerationNone: return isUnavailable
    # The pre-check of `insertIfConsumerAlive`: a call that starts after the
    # close is refused even when its element is a duplicate.
    if loadU64Acquire(s.shards[0].base, ShOffConsumerAlive) != gen:
      noteRefused(s.shards[0].base, gen)
      return isUnavailable
    var gone = false
    insertAt(s, blob, gen, checked = true, gone)

  proc insertIfConsumerAlive*[K](s: var ShmGSetT[K]; blob: openArray[byte];
      consumerGone: var bool): InsertStatus =
    ## `insert` behind the ADMISSION check that `collectFinal` closes; the
    ## insert path of `transport.emit`. A refusal returns `isUnavailable` and
    ## sets `consumerGone`; nothing is published.
    ##
    ## Each step that writes (a slot claim, a loss marker) raises the chain's
    ## in-flight count FIRST and only then reads the consumer-liveness token,
    ## both sequentially consistent, while `collectFinal` stores "gone" first
    ## and only then reads the count. In any interleaving one side sees the
    ## other: either this read sees "gone", and the step is refused (the count
    ## is lowered and nothing is published), or the consumer's drain sees the
    ## raise and waits for the lower, which follows the slot CAS. So an insert
    ## this call admits is never published behind a final union that reports
    ## itself complete. Checking the token BEFORE raising the count would not
    ## give that: the consumer could close, find the count zero and read the
    ## union between the check and the raise. The check runs again after every
    ## raise, including the retry after a growth, because the consumer may
    ## close between them.
    ##
    ## The token is also read once, with acquire, before the probe, so a late
    ## call is refused even when its element is already present (a duplicate
    ## writes nothing and would otherwise return `isExists`). That read is not
    ## part of the handshake, but its refusal is counted like the others: a
    ## refused insert makes the generation's final union incomplete.
    ##
    ## The token holds the generation it admits, and each check compares it
    ## with the generation this call read first. A call that read a generation
    ## the chain has since recycled is refused, and writes nothing, however far
    ## it got (see `insert`).
    ##
    ## A chain with no live generation reads as a gone consumer, as
    ## `consumerAlive` reports it. `isUnavailable` with `consumerGone` false is
    ## a view that is not attached.
    consumerGone = false
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil:
      return isUnavailable
    let b = s.shards[0].base
    let gen = headerGeneration(b)          # FIRST, as in `consumerAlive`
    if gen == GenerationNone:
      consumerGone = true
      return isUnavailable
    if loadU64Acquire(b, ShOffConsumerAlive) != gen:
      noteRefused(b, gen)
      consumerGone = true
      return isUnavailable
    insertAt(s, blob, gen, checked = true, consumerGone)

  proc insertNoGrowAt(K: typedesc; sm: var ShardMap; blob: openArray[byte];
      gen: uint64; checked: bool; gone: var bool): InsertStatus =
    ## The body of `insertNoGrow` and `insertNoGrowIfConsumerAlive`: shard0
    ## only, never grows. Async-signal-safe. Writes are counted in flight and,
    ## with `checked`, admission-checked, as in `insertAt`.
    mixin primaryKeySpan, hashKey, identityFp
    if not sm.isDrained:
      let span = primaryKeySpan(K, blob)
      let keyHash = hashKey(K, blob.toOpenArray(span.a, span.b))
      let ifp = identityFp(K, blob, keyHash)
      case insertIntoShard(K, sm, blob, keyHash, ifp, gen, sm.base, checked)
      of siInserted: return isInserted
      of siExists: return isExists
      of siConsumerGone:
        gone = true
        return isUnavailable
      of siNeedGrow: discard
    if not lossMarker(sm.base, gen, checked):
      gone = true
      return isUnavailable
    isSaturated

  proc insertNoGrow*[K](s: var ShmGSetT[K]; blob: openArray[byte]): InsertStatus =
    ## ASYNC-SIGNAL-SAFE insert, for a producer that must publish one element
    ## from a context where `insert` is not allowed to run: a signal handler,
    ## or a process with no file descriptor left. `insert` may have to map or
    ## create a shard (strings, a seq resize, file creation), and none of that
    ## is safe there. This call never does.
    ##
    ## It touches only shard0, through the mapping copied when the producer
    ## attached, so it reads no seq, allocates nothing, takes no lock, opens no
    ## file and makes no system call. The insert itself is the same lock-free
    ## slot claim as `insert`: an arena reserve by CAS, a copy, a publish CAS.
    ## A signal that interrupts a half-done insert on its own thread races it
    ## as one more producer would. Shard0 is never unmapped while the view is
    ## attached, and every reader unions all shards, so an element placed in
    ## shard0 after the chain has grown is read like any other.
    ##
    ## When shard0 cannot take the element (its table or arena is full for this
    ## generation, or a flattener drained it), the call does not grow the
    ## chain. It bumps shard0's growth-failure counter instead (one CAS loop on
    ## mapped memory) and returns `isSaturated`. A consumer already grades a
    ## chain with `growthFailures() > 0` incomplete, so the evidence is never
    ## dropped silently. That counter then also counts "an element could not be
    ## published without growing", not only an OOM growth failure. Both mean the
    ## set is missing an element its producer had.
    ##
    ## Returns `isInserted` / `isExists` when the element is in shard0,
    ## `isSaturated` after bumping the counter, and `isUnavailable` when the
    ## view is not an attached producer (never attached, or detached).
    ##
    ## Its writes are counted in flight like `insert`'s (two CAS on shard0's
    ## header around a slot claim or a loss marker, still signal-safe), and
    ## like `insert` it is admission-checked: one that starts after
    ## `collectFinal` closed admission returns `isUnavailable` with nothing
    ## published, a duplicate included. The checks are loads of mapped
    ## memory, so the call stays signal-safe. `insertNoGrowIfConsumerAlive` is
    ## the same insert that also says why it was refused.
    if not atomicLoadN(addr s.noGrowReady, ATOMIC_ACQUIRE): return isUnavailable
    var sm = s.noGrowShard0
    if sm.base.isNil: return isUnavailable
    let gen = headerGeneration(sm.base)
    if gen == GenerationNone: return isUnavailable
    if loadU64Acquire(sm.base, ShOffConsumerAlive) != gen:
      noteRefused(sm.base, gen)
      return isUnavailable
    var gone = false
    insertNoGrowAt(K, sm, blob, gen, checked = true, gone)

  proc insertNoGrowIfConsumerAlive*[K](s: var ShmGSetT[K];
      blob: openArray[byte]; consumerGone: var bool): InsertStatus =
    ## `insertNoGrow` behind the same admission check as
    ## `insertIfConsumerAlive`, in the same order (each write raises the
    ## in-flight count, then reads the liveness token, both sequentially
    ## consistent), with the same acquire pre-check for late duplicates,
    ## through shard0's copied mapping only, so it stays async-signal-safe.
    ## The insert path of `transport.emitNoGrow`. A chain with no live
    ## generation reads as a gone consumer here too.
    consumerGone = false
    if not atomicLoadN(addr s.noGrowReady, ATOMIC_ACQUIRE): return isUnavailable
    var sm = s.noGrowShard0
    if sm.base.isNil: return isUnavailable
    let gen = headerGeneration(sm.base)
    if gen == GenerationNone:
      consumerGone = true
      return isUnavailable
    if loadU64Acquire(sm.base, ShOffConsumerAlive) != gen:
      noteRefused(sm.base, gen)
      consumerGone = true
      return isUnavailable
    insertNoGrowAt(K, sm, blob, gen, checked = true, consumerGone)

  proc contains*[K](s: var ShmGSetT[K]; blob: openArray[byte]): bool =
    ## Identity membership across the whole chain (probing; the set's elements
    ## are never mutated). For the
    ## reader's authoritative distinct set use `snapshot`; to enumerate everything
    ## sharing `blob`'s primary key use `withPrimaryKey`.
    ##
    ## A `false` is only as good as the shards this process could map: a shard
    ## whose file is present but would not map is skipped and COUNTED in
    ## `growthFailures` (see `noteUnmappableShard`), so check that counter
    ## AFTER the call before trusting an absence.
    mixin primaryKeySpan, hashKey, identityFp
    if not s.available: return false
    let span = primaryKeySpan(K, blob)
    let keyHash = hashKey(K, blob.toOpenArray(span.a, span.b))
    let ifp = identityFp(K, blob, keyHash)
    let gen = currentGeneration(s)
    if gen == GenerationNone: return false
    # Bound re-read per step, not snapshotted — see `withPrimaryKeyHash`.
    var k = 0
    while k < chainCount(s):
      if not openShard(s, k, patient = false):
        noteUnmappableShard(s, k)
        inc k; continue
      let sm = s.shards[k]
      if sm.isDrained:
        inc k; continue
      let mask = uint64(sm.cap - 1)
      var idx = int(keyHash and mask)
      var probes = 0
      while probes < sm.cap:
        let entry = loadU64Acquire(sm.base, sm.slotsOff + idx * SlotSize)
        if not slotIsLive(entry, gen): break
        if entryMatches(K, sm.base, entry, ifp, blob): return true
        idx = (idx + 1) and int(mask); inc probes
      inc k
    false

  # --- prefix (probe-run) enumeration ---------------------------------------

  iterator withPrimaryKeyHash*[K](s: var ShmGSetT[K];
      keyHash: uint64): ElemView =
    ## Walk the probe run of `keyHash` — from its home slot to the first EMPTY
    ## slot — in every shard of the chain, OLDEST shard first, yielding a
    ## zero-copy view of every element found (INCLUDING foreign keys that hash
    ## into the same run: the caller filters, one comparison each). No stored
    ## chain, no chain-length counter, no pointer update: the run IS the
    ## enumeration. Nothing is ever deleted, so a run is never punctured and the
    ## walk can neither terminate early nor miss a present element.
    ##
    ## Completeness across the chain: an element only ever lands in shard
    ## `chainCount-1` as observed by its inserter, and `chainCount` is monotone
    ## in shard0, so `0 ..< chainCount` covers every element-bearing shard. This
    ## walk therefore performs NO syscall once every present shard is mapped and
    ## every retired index has been probed once by this handle (`openShard`
    ## remembers a retired index; it does not `stat` it on each walk).
    ##
    ## A shard this process cannot map is skipped. If its file is gone it was
    ## retired and nothing is lost; if its file is PRESENT the walk is missing
    ## elements, and that skip is counted in `growthFailures` (see
    ## `noteUnmappableShard`). A caller that derives "this is everything" from
    ## the walk must read `growthFailures` AFTER the walk, not before it.
    ##
    ## OLDEST-FIRST IS LOAD-BEARING under flattening: a flattener copies a
    ## shard's live elements FORWARD and only then marks the source drained, so a
    ## reader that visits the source before the destination sees the elements in
    ## one place or the other (or both), never in neither.
    if s.available:
      # The bound is re-read each step, NOT snapshotted at entry. A flatten
      # migrates elements into the newest shard, which is exactly what makes the
      # chain grow; if the walk fixed its bound at entry it would never visit a
      # shard created mid-walk, while still skipping the drained source those
      # elements came from — losing an element that was observable when the walk
      # began and is still in the set. `chainCount` is monotone and each shard is
      # four times the last, so re-reading terminates.
      let gen = currentGeneration(s)
      var k = 0
      while gen != GenerationNone and k < chainCount(s):
        if not openShard(s, k, patient = false):
          noteUnmappableShard(s, k)
          inc k; continue
        let sm = s.shards[k]
        if sm.isDrained:
          inc k; continue
        let mask = uint64(sm.cap - 1)
        var idx = int(keyHash and mask)
        var probes = 0
        while probes < sm.cap:
          let entry = loadU64Acquire(sm.base, sm.slotsOff + idx * SlotSize)
          if not slotIsLive(entry, gen): break  # end of the run
          let off = slotEntryOff(entry)
          yield ElemView(
            data: cast[ptr UncheckedArray[byte]](addr sm.base[off + ArenaRecBytes]),
            len: int(loadU32Acquire(sm.base, off + ArenaRecLen)),
            shardIndex: k, slotIndex: idx)
          idx = (idx + 1) and int(mask); inc probes
        inc k

  iterator withPrimaryKey*[K](s: var ShmGSetT[K]; key: openArray[byte]): ElemView =
    ## `withPrimaryKeyHash` over `hashKey(key)` — the SAME hash function, applied
    ## to the SAME bytes an insert hashes (`blob[primaryKeySpan]`), so a lookup
    ## provably starts at the home slot the insert used.
    mixin hashKey
    for v in withPrimaryKeyHash(s, hashKey(K, key)): yield v

  iterator shardElements*[K](s: var ShmGSetT[K]; k: int): ElemView =
    ## Every published element of ONE shard, in slot order (what a flattener
    ## walks). Yields nothing for an unmapped/retired shard.
    if s.available and openShard(s, k, patient = false):
      let gen = currentGeneration(s)
      let sm = s.shards[k]
      for idx in 0 ..< sm.cap:
        let entry = loadU64Acquire(sm.base, sm.slotsOff + idx * SlotSize)
        if not slotIsLive(entry, gen): continue
        let off = slotEntryOff(entry)
        yield ElemView(
          data: cast[ptr UncheckedArray[byte]](addr sm.base[off + ArenaRecBytes]),
          len: int(loadU32Acquire(sm.base, off + ArenaRecLen)),
          shardIndex: k, slotIndex: idx)

  # --- policy-owned control words -------------------------------------------

  proc controlWord*[K](s: var ShmGSetT[K]; i: int): uint64 =
    ## Acquire-read extra control word `i` from shard0's control block.
    mixin extraControlWords
    doAssert i >= 0 and i < extraControlWords(K), "control word out of range"
    if not s.available or s.shards.len == 0: return 0
    loadU64Acquire(s.shards[0].base, ShOffExtraControl + i * 8)

  proc controlWordFetchAdd*[K](s: var ShmGSetT[K]; i: int; d: uint64): uint64 =
    ## Atomically add `d` to extra control word `i`; returns the PREVIOUS value.
    ## (A generation counter allocates with `controlWordFetchAdd(i, 1) + 1`.)
    mixin extraControlWords
    doAssert i >= 0 and i < extraControlWords(K), "control word out of range"
    if not s.available or s.shards.len == 0: return 0
    fetchAddU64(s.shards[0].base, ShOffExtraControl + i * 8, d)

  proc controlWordBumpTo*[K](s: var ShmGSetT[K]; i: int; target: uint64): uint64 =
    ## Monotonically raise extra control word `i` to at least `target` with a CAS
    ## loop; returns the value afterwards. This is how a supersession publishes a
    ## generation it computed from an observed tombstone without ever lowering
    ## the counter.
    mixin extraControlWords
    doAssert i >= 0 and i < extraControlWords(K), "control word out of range"
    if not s.available or s.shards.len == 0: return 0
    let b = s.shards[0].base
    let off = ShOffExtraControl + i * 8
    var cur = loadU64Acquire(b, off)
    while cur < target:
      if casU64(b, off, cur, target): return target
    max(cur, target)

  proc discoverMaxShard[K](s: var ShmGSetT[K]): int =
    ## The highest shard index to union: max(chainCount-1, any shard file found
    ## on disk). The directory scan catches a shard whose chain-count bump was
    ## lost to a producer crash (publish-before-write robustness, README
    ## "Growth by sharding").
    result = chainCount(s) - 1
    let prefix = extractFilename(s.basePrefix) & ".shard"
    try:
      for _, p in walkDir(s.dir):
        let name = extractFilename(p)
        if name.startsWith(prefix):
          let suffix = name[prefix.len .. ^1]
          try:
            let k = parseInt(suffix)
            if k > result: result = k
          except ValueError: discard
    except CatchableError: discard

  iterator items*[K](s: var ShmGSetT[K]): seq[byte] =
    ## SINGLE-THREADED reader: union all shards, deduplicated (README "The
    ## single-threaded union reader"). It is the depfile's source of truth only
    ## as `collectFinal`'s walk, after admission closed and inserts drained:
    ## while a producer may still be attached, an insert can publish into a
    ## slot this walk has already passed. Union is the G-Set's semilattice join, so duplicates across
    ## shards and partial/last-shard writes fold cleanly; ordering is irrelevant
    ## (the output is canonicalized).
    ## Shards are visited oldest-first, and a drained shard is skipped — see
    ## `withPrimaryKeyHash` for why that order is the safe one under flattening.
    ## A shard whose file is present but will not map is skipped too, and that
    ## skip is counted in `growthFailures`: a consumer that reads the counter
    ## AFTER the union grades the result incomplete instead of taking it for
    ## the whole set.
    if s.available:
      var seen = initHashSet[seq[byte]]()
      let gen = currentGeneration(s)
      let maxK = discoverMaxShard(s)
      for k in 0 .. maxK:
        if not openShard(s, k, patient = false):
          noteUnmappableShard(s, k)
          continue
        let sm = s.shards[k]
        if sm.isDrained: continue
        for idx in 0 ..< sm.cap:
          let entry = loadU64Acquire(sm.base, sm.slotsOff + idx * SlotSize)
          if not slotIsLive(entry, gen): continue
          let off = slotEntryOff(entry)
          let n = int(loadU32Acquire(sm.base, off + ArenaRecLen))
          var elem = newSeq[byte](n)
          if n > 0:
            copyMem(addr elem[0], addr sm.base[off + ArenaRecBytes], n)
          if not seen.containsOrIncl(elem):
            yield elem

  proc snapshot*[K](s: var ShmGSetT[K]): seq[seq[byte]] =
    ## Materialise the merged distinct set (convenience over `items`).
    for e in s.items: result.add e

  proc shardCount*[K](s: var ShmGSetT[K]): int =
    ## Number of shards linked so far (>= 1). The shard-append metric.
    if not s.available: return 0
    discoverMaxShard(s) + 1

  proc insertShardIndex*[K](s: var ShmGSetT[K]): int =
    ## The index of the shard `insert` targets right now: the chain count
    ## minus one, or -1 when the set is not attached. It only ever rises.
    ##
    ## This is NOT `shardCount() - 1`. A grower links its new shard before it
    ## bumps the chain count, so the directory (which `shardCount` and every
    ## reader scan) can hold one shard more than the count that inserts follow:
    ## a grower stopped between the two steps, or a file left at the next name.
    ## A flattener must take the upper bound of its range from here: a shard
    ## at or above this index is where new inserts go, so copying it "forward"
    ## copies it into itself. A shard below it is no longer the target of any
    ## insert that STARTS now. An insert that read the count before the chain
    ## grew can still be in flight toward such a shard; see `markShardDrained`.
    if not s.available: return -1
    chainCount(s) - 1

  proc claimedSlots*[K](s: var ShmGSetT[K]): uint64 =
    ## Sum of claimed slots across shards. An UPPER bound on distinct elements
    ## (an element inserted before and after a grow is counted in two shards);
    ## the exact distinct count is `snapshot().len`.
    if not s.available: return 0
    let gen = currentGeneration(s)
    let maxK = discoverMaxShard(s)
    for k in 0 .. maxK:
      if openShard(s, k, patient = false):
        result += genStampedValue(
          loadU64Relaxed(s.shards[k].base, ShOffOccupied), gen)

  proc chainBudgetBytes*[K](s: var ShmGSetT[K]): uint64 =
    ## The chain's total shard-byte budget set by its owner; 0 = none.
    if not s.available or s.shards.len == 0: return 0
    loadU64Relaxed(s.shards[0].base, ShOffChainBudget)

  proc growthFailures*[K](s: var ShmGSetT[K]): uint64 =
    ## SIGNALLED saturation count (failed growths, newest-shard map failures on
    ## insert, `insertNoGrow` refusals, and reader walks that skipped a shard
    ## whose file is present but would not map) FOR THE CURRENT
    ## GENERATION. Nonzero ⇒ the consumer surfaces `mcIncomplete`; it is NEVER a
    ## silent drop. A recycled chain does not inherit the previous action's
    ## saturation — it starts empty with all its shards already grown, so the
    ## condition that produced it is gone.
    if not s.available or s.shards.len == 0: return 0
    genStampedValue(loadU64Relaxed(s.shards[0].base, ShOffGrowthFailed),
      currentGeneration(s))

  proc markConsumerGone*[K](s: var ShmGSetT[K]) =
    ## Announce that the consumer is no longer reading, so a late producer's
    ## `emit` fast-fails (LF-4) instead of writing into an orphan. NOT terminal
    ## any more: `reset` re-arms the token as part of recycling the chain.
    if s.available and s.shards.len > 0 and not s.shards[0].base.isNil:
      storeU64Release(s.shards[0].base, ShOffConsumerAlive, 0)

  proc runId*[K](s: ShmGSetT[K]): string =
    ## The chain's RUN IDENTITY, read from shard0's header. Available to a
    ## producer that only ever saw `path0` as well as to the owner, and it is the
    ## single source of truth: no caller (the reaper included) may re-derive it
    ## from a file name, which is what lets a chain be recycled and re-stamped
    ## without renaming a file.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return ""
    headerRunId(s.shards[0].base)

  proc consumerAlive*[K](s: ShmGSetT[K]): bool =
    ## Whether the host/consumer that owns shard0 is still registered as live
    ## (LF-4). The producer interface (`transport`) surfaces this as
    ## `emConsumerGone` so a monitored process learns to stop writing to an
    ## orphaned segment instead of silently accumulating unread state.
    ##
    ## ORDERING — the generation is acquire-loaded FIRST, deliberately, and the
    ## liveness token only after it. `reset` re-arms the token and THEN
    ## release-stores the generation, so this acquire synchronises-with that
    ## release and makes the re-armed token visible to anything that follows.
    ## The guarantee it buys is exactly the one the recycled chain needs: *the
    ## liveness token is never observable as GONE under the current generation*.
    ## Without the ordering, a producer attaching to a freshly recycled chain
    ## could observe the pre-reset `gone` and fast-fail with `emConsumerGone` —
    ## monitored by nobody, and silently.
    ##
    ## The token holds the GENERATION it admits inserts for (0 once closed),
    ## so "alive" means "alive for the generation just read". A token re-armed
    ## for a newer generation reads as gone to a caller that read an older one.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return false
    let b = s.shards[0].base
    let gen = headerGeneration(b)
    if gen == GenerationNone: return false
    loadU64Acquire(b, ShOffConsumerAlive) == gen

  # --- generation / recycling ------------------------------------------------

  proc generation*[K](s: ShmGSetT[K]): uint64 =
    ## The chain's current generation (1 for a freshly created chain, one more
    ## per successful `reset`). Every slot and counter stamped with any other
    ## value reads as empty.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil:
      return GenerationNone
    headerGeneration(s.shards[0].base)

  proc attachedProducers*[K](s: ShmGSetT[K]): int =
    ## How many producers could still be mid-insert: registry entries whose pid
    ## is ALIVE, plus any that could not be registered. This is the predicate
    ## `reset` refuses on, exposed so a caller can ask before trying (and so the
    ## refusal is testable as an observable fact rather than as a comment).
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return 0
    liveProducerCount(s.shards[0].base, reclaim = false)

  proc untrackedProducers*[K](s: ShmGSetT[K]): int =
    ## Of those, how many the chain could NOT record a pid for because the
    ## registry was full. Nonzero is what turns a refusal from transient
    ## (`rsBusyProducers`) into possibly permanent (`rsProducersUntracked`).
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return 0
    liveProducerCounts(s.shards[0].base, reclaim = false).untracked

  proc producerAttaches*[K](s: ShmGSetT[K]): uint64 =
    ## How many producers have successfully attached to this chain UNDER THE
    ## CURRENT GENERATION (reset to 0 by recycling, like every other counter).
    ##
    ## This is the host-side half of the version-skew diagnostic. A producer
    ## built against a different header layout revision cannot attach, and it
    ## cannot report anything into a file whose shape it does not know — so the
    ## host would otherwise see only an empty dependency set, indistinguishable
    ## from "the action genuinely touched nothing". With this counter the two
    ## separate: *elements == 0 AND producerAttaches == 0*, for an action that
    ## definitely spawned processes, is the fingerprint of a skewed (or
    ## un-injected) producer, whereas *elements == 0 AND producerAttaches > 0*
    ## means the producers really did attach and really did observe nothing.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil: return 0
    genStampedValue(loadU64Acquire(s.shards[0].base, ShOffProducerAttaches),
      headerGeneration(s.shards[0].base))

  proc collectFinal*[K](s: var ShmGSetT[K]; bound: Duration): FinalUnion =
    ## The union that is EVIDENCE: the source of truth for the depfile. A
    ## plain `items` walk is not that union while a producer is still
    ## attached: the producer can publish into a slot the walk has already
    ## passed, its insert reports success, and the element is in neither the
    ## walk nor any loss counter. This takes it in three steps:
    ##
    ## 1. CLOSE ADMISSION. Mark the consumer gone (sequentially consistent),
    ##    so every insert that starts afterwards is refused: `transport.emit`
    ##    and `transport.emitNoGrow` report `emConsumerGone`, and the core
    ##    `insert`, `insertNoGrow` and their `IfConsumerAlive` forms report
    ##    `isUnavailable`.
    ## 2. DRAIN. Wait, up to `bound`, until the producer registry shows no live
    ##    producer (tracked or untracked) and the chain's count of inserts in
    ##    flight is zero. An admitted insert raises that count before it reads
    ##    the liveness token, for every slot claim it makes (every insert
    ##    form does), so one that got past step 1 is seen here
    ##    and waited for.
    ## 3. UNION. Walk every shard once (`items`) and return the elements, with
    ##    `complete = true` when step 2 finished and no insert was refused
    ##    under this generation. It is `false` when the
    ##    bound ran out first (a producer that is still alive, one the registry
    ##    does not track, or an insert whose process died before it lowered the
    ##    count), when an insert was refused (its element may be missing from
    ##    the union), and when the chain was recycled or retired while the call
    ##    ran. The union is returned either way, and an incomplete one must be
    ##    reported as incomplete, never as final.
    ##
    ## So an insert that returned `emInserted` is in a complete result, an
    ## insert refused (`emConsumerGone`, `isUnavailable`) before the result
    ## was taken makes
    ## it incomplete, and an incomplete result says so. A refusal is counted
    ## inside the insert's in-flight window, so one that a running drain saw
    ## is counted before the drain ends. A refusal that happens after this
    ## call has returned cannot change the union it returned; its producer
    ## is still refused. A call refused before its probe is counted
    ## too, so a refused duplicate (an element already in the union) also makes
    ## the result incomplete. That is deliberate: the rule can only under-claim
    ## (report a whole union as incomplete), never over-claim. `complete` says
    ## nothing about saturation:
    ## read `growthFailures` after the call as well, as for any union. A loss
    ## marker is counted in flight like a slot claim, so one that a drained
    ## insert set is already visible there. One marker is never refused: the
    ## one for a newest shard a flattener drained (`insertAt`), because that
    ## damage predates the insert. It publishes no element, but an insert that
    ## passed its admission pre-check before the close can still set it after
    ## this call has returned.
    ##
    ## `complete = false` can be SPURIOUS: it means "not shown complete", not
    ## "an element is missing". The registry counts every live process that
    ## attached a producer view and has not detached it, whether or not it
    ## will insert again. A producer stopped by a debugger, a zombie that its
    ## parent has not reaped yet (its pid still answers), and a producer view
    ## held open in this very process (a test, or a host that attached one for
    ## its own use) all keep the result incomplete until `bound` runs out.
    ## A `bound` too short for the producers' exit does the same, and so does
    ## a refused duplicate.
    ##
    ## Admission stays closed afterwards (`finish` or the pool's `release`
    ## follows; only `reset` re-arms it). Consumer-only: on a producer view, or
    ## on a view that is not attached, it closes nothing and returns an empty,
    ## incomplete result.
    ##
    ## Every insert form is refused after the close: `insert`,
    ## `insertNoGrow` and their `IfConsumerAlive` forms (`emit`, `emitNoGrow`
    ## in the transport) all read the liveness token after each in-flight
    ## raise, and before their probe. A producer the registry does not show
    ## (a forked child inserting through the handle it inherited) is
    ## therefore refused like any other once this call has closed admission.
    if not s.available or not s.isConsumer or s.shards.len == 0 or
        s.shards[0].base.isNil:
      return FinalUnion(complete: false)
    let b = s.shards[0].base
    let gen = headerGeneration(b)
    if gen == GenerationNone: return FinalUnion(complete: false)
    # The deadline is computed BEFORE admission closes, so nothing between
    # the close and the drain can fail. Plain int64 nanoseconds (MonoTime's
    # comparison operators do not resolve inside this generic when it is
    # instantiated from another module), saturating: `inNanoseconds` of a
    # bound past ~292 years would overflow, so such a bound waits forever.
    const NsPerSec = 1_000_000_000'i64
    let boundSecs = bound.inSeconds
    let wait =
      if boundSecs < 0'i64 or (boundSecs == 0'i64 and bound.inNanoseconds < 0'i64):
        0'i64
      elif boundSecs >= high(int64) div NsPerSec - 1: high(int64)
      else: bound.inNanoseconds
    let start = getMonoTime().ticks
    let deadline = if wait > high(int64) - start: high(int64) else: start + wait
    # A cap on the polls as well as the clock, so a monotonic clock that does
    # not advance cannot hold the drain past its bound: 64 yields, then one
    # sleep of at least 1 ms per poll.
    const YieldPolls = 64
    let waitMs = wait div 1_000_000'i64
    let maxPolls = if waitMs >= high(int64) - YieldPolls - 1: high(int64)
                   else: waitMs + YieldPolls + 1
    # 1. Close admission: the store half of the admission handshake.
    storeU64Seq(b, ShOffConsumerAlive, 0'u64)
    # 2. Drain. Inserts take microseconds, so yield first; a producer that is
    # still attached takes as long as its process does, so then sleep.
    var drained = false
    var polls = 0'i64
    while true:
      let live = liveProducerCounts(b, reclaim = false)
      if live.tracked == 0 and live.untracked == 0 and
          insertsInFlight(b, gen) == 0'u64:
        drained = true
        break
      if polls >= maxPolls or getMonoTime().ticks >= deadline: break
      scheduleHook(spFinalDrainPoll)
      inc polls
      if polls <= YieldPolls: yieldThread() else: sleep(1)
    # 3. Union. Read again after the walk: a chain recycled while this ran
    # (only its owner, this caller, may reset it, so that is a misuse) is not
    # the chain that was drained, and a RETIRED chain's files may have been
    # unlinked under the walk, which then skips them as flattened. The refusal
    # count is read last, so a refusal counted before the walk ended is seen.
    for e in s.items: result.elements.add e
    let refused = genStampedValue(loadU64Seq(b, ShOffAdmissionRefused), gen)
    result.complete = drained and refused == 0'u64 and
      headerGeneration(b) == gen and
      (loadU32Acquire(b, ShOffFlags) and ShFlagChainRetired) == 0'u32

  proc shardLayoutRevision*(path: string): int =
    ## The header layout revision of any file, or -1 if it was not written by
    ## this library at all. Reads eight bytes at offset 0 and trusts nothing
    ## else, because the magic word's position and its frozen high bytes
    ## (`ShmGSetMagicBase`) are the ONLY things guaranteed to be common across
    ## revisions.
    ##
    ## This is the operator-facing half of the version-skew diagnostic: given a
    ## `path0` that a producer refused, anyone — the host, a test, a human — can
    ## compare this against `ShmGSetLayoutRevision` and get "the chain is
    ## revision 2, this build speaks revision 3" instead of an empty set.
    result = -1
    let fd = openReadOnly(path)
    if not fd.isValid: return
    var buf: array[8, byte]
    var got = 0
    while got < 8:
      let n = readSome(fd, addr buf[got], 8 - got)
      if n <= 0: break
      got += n
    closeFile(fd)
    if got < 8: return
    var magic: uint64
    copyMem(addr magic, addr buf[0], 8)
    if (magic and MagicRevisionMask) != ShmGSetMagicBase: return
    result = int(magic and not MagicRevisionMask)

  when defined(shmGSetScheduleHooks):
    proc forceGenerationForTest*[K](s: var ShmGSetT[K]; g: uint64) =
      ## TEST-ONLY seam (`-d:shmGSetScheduleHooks`, like `setForcedNextMapBase`):
      ## drive the chain's generation counter directly, so the once-per-4.29e9
      ## exhaustion path is reachable in a test instead of being reasoned about.
      ## It moves the generation word ONLY: the liveness token keeps admitting
      ## the generation it was armed for, so an insert at any other forced
      ## generation is refused (`isUnavailable`). A test that inserts at the
      ## forced generation forces the one before it and `reset`s into it.
      if s.available and s.shards.len > 0 and not s.shards[0].base.isNil:
        storeU64Release(s.shards[0].base, ShOffGeneration, g)

    proc admissionCountsForTest*[K](s: ShmGSetT[K]):
        tuple[inFlight, stale, refused: uint64] =
      ## TEST-ONLY seam (`-d:shmGSetScheduleHooks`): the current generation's
      ## count of inserts in flight, the count still in flight from recycled
      ## generations, and the current generation's count of refused
      ## admission-checked inserts, as `collectFinal` reads them.
      if s.available and s.shards.len > 0 and not s.shards[0].base.isNil:
        let b = s.shards[0].base
        let gen = headerGeneration(b)
        result = (insertsInFlight(b, gen), loadU64Seq(b, ShOffStaleInFlight),
          genStampedValue(loadU64Seq(b, ShOffAdmissionRefused), gen))

  proc reset*[K](s: var ShmGSetT[K]; runId: string): ResetStatus =
    ## Recycle this chain into a FRESH, EMPTY set that keeps every shard it has
    ## already grown, and re-stamp it with `runId`. Consumer-only. O(1) at any
    ## chain size. See `ResetStatus` for the refusals.
    ##
    ## WHY IT REFUSES. Reset is sound only if no producer of the finished action
    ## can still insert. A producer that is still attached when the generation
    ## flips reads the NEW generation at its next insert, and its element is
    ## attributed to the NEXT action — a wrong dependency set, the cardinal sin.
    ## (An insert already running when the generation flips read the old one;
    ## that case is kept out of the new set without waiting, see NOT WAITED FOR
    ## below.) "The monitored tree exited" is the natural quiescence point but it is
    ## exactly what the orphaned-descendant incident (README "Design
    ## background") showed cannot be assumed, so this checks the chain's own
    ## producer registry and returns `rsBusyProducers` rather than trusting the
    ## caller's lifecycle.
    ##
    ## Checking quiescence is not enough on its own: a producer could attach in
    ## the window BETWEEN the check and the commit and then insert under the new
    ## generation, putting the finished action's bytes into the next one's set.
    ## So the check is bracketed by a SEAL. Reset stores the seal and then scans
    ## the registry; an attaching producer claims its registry entry and then
    ## reads the seal. Both pairs are sequentially consistent, which is exactly
    ## what forbids "neither side sees the other" (see `loadU64Seq`) — the
    ## producer either shows up in the scan, and the reset refuses, or it sees
    ## the seal and backs out.
    ##
    ## ORDER OF OPERATIONS — everything is written BEFORE the generation store,
    ## which is the single release-published commit point:
    ##
    ##   0. the seal, then the quiescence scan (above);
    ##   1. the new identity, into the runId slot the NEXT generation selects
    ##      (never the one the current generation is reading);
    ##   2. the consumer-liveness token, RE-ARMED with the new generation —
    ##      `markConsumerGone` is not terminal any more. A producer that
    ##      attaches to the new generation must never observe a dead consumer
    ##      and fast-fail with `emConsumerGone`; `consumerAlive` reads the
    ##      generation first with an acquire, so observing the new generation
    ##      implies observing the re-armed token. An insert that read the
    ##      OLD generation finds a token that is not its own and
    ##      is refused;
    ##   3. the generation itself, one release store. A crash BEFORE it leaves
    ##      the chain fully-old — old generation, old identity, old contents,
    ##      every shard file still linked. A crash after it leaves it fully-new.
    ##      There is no half-reset state, because nothing else changed. The seal
    ##      is dropped last, and a host that dies still holding it only makes
    ##      producers back off from a chain whose owner is gone.
    ##
    ## Nothing is zeroed. The slot tables and arenas of every shard keep their
    ## bytes; they are unreachable under the new generation, and the arena bump
    ## pointers rebase themselves on first use (`reserveArena`). That is what
    ## makes the cost independent of what the chain grew to.
    ##
    ## NOT WAITED FOR: an insert already in flight. The registry shows every
    ## producer that attached, but not an insert through a handle that is no
    ## longer registered (a fork child's inherited copy after its owner
    ## detached), and this does not wait for the in-flight count either: a
    ## producer that died in flight would hold every later reset. Such an
    ## insert read the old generation, so it is kept out of the new one
    ## instead: it writes nothing once it meets the new generation (the
    ## in-flight word, the arena's bump pointer or a slot it would claim), it
    ## is refused by the re-armed token, and arenas are not
    ## rebased under it (`reserveArena`). What it published under the old
    ## generation reads as empty in the new one.
    if not s.available or s.shards.len == 0 or s.shards[0].base.isNil:
      return rsUnavailable
    if not s.isConsumer: return rsNotConsumer
    if not validRunId(runId): return rsInvalidRunId
    let b = s.shards[0].base
    let cur = headerGeneration(b)
    if cur == GenerationNone: return rsUnavailable
    if cur >= MaxGeneration: return rsGenerationExhausted
    storeU64Seq(b, ShOffResetSeal, 1'u64)
    let live = liveProducerCounts(b, reclaim = true)
    if live.tracked > 0 or live.untracked > 0:
      storeU64Seq(b, ShOffResetSeal, 0'u64)
      return (if live.tracked > 0: rsBusyProducers else: rsProducersUntracked)
    let next = cur + 1
    scheduleHook(spBeforeRunIdStamp)
    writeRunIdSlot(b, next, runId)
    scheduleHook(spBeforeLivenessRearm)
    storeU64Relaxed(b, ShOffConsumerBoot, s.boot)
    storeU64Relaxed(b, ShOffConsumerPid, currentPid())
    storeU64Release(b, ShOffConsumerAlive, next)
    scheduleHook(spBeforeGenerationPublish)
    storeU64Release(b, ShOffGeneration, next)   # COMMIT
    scheduleHook(spAfterGenerationPublish)
    storeU64Seq(b, ShOffResetSeal, 0'u64)
    rsReset

  # --- flatten / retire ------------------------------------------------------

  proc shardIsDrained*[K](s: var ShmGSetT[K]; k: int): bool =
    ## Whether shard `k` has been flattened forward and may be skipped. A missing
    ## (already retired) shard counts as drained.
    if not s.available: return false
    if not openShard(s, k, patient = false): return true
    s.shards[k].isDrained

  proc markShardDrained*[K](s: var ShmGSetT[K]; k: int): bool {.discardable.} =
    ## Publish "every live element of shard `k` now also lives in a newer shard".
    ## MUST be called only after those copies have succeeded: the flag is what
    ## permits readers to skip the shard. Never cleared. shard0 is never drained
    ## (it carries the control block).
    ##
    ## Refuses (returns false) the shard inserts target and any shard above it,
    ## i.e. every `k >= insertShardIndex()`. Copying such a shard "forward"
    ## copies it into itself, so draining it would hide every element it holds
    ## and every element inserted into it afterwards. The chain count only
    ## rises, so a shard below the insert target stays below it: a concurrent
    ## grower cannot turn an accepted shard back into the insert target.
    ##
    ## NOT COVERED: an insert already in flight. `insert` reads the count once
    ## per attempt. If the chain then grows and a flattener copies and drains
    ## the shard that insert chose before its slot claim lands, the element is
    ## published in a drained shard and no reader sees it. Nothing here
    ## excludes that; a caller that drains shards while other processes insert
    ## must tolerate it or prevent it.
    if not s.available or k <= 0: return false
    if k >= chainCount(s) - 1: return false
    if not openShard(s, k, patient = false): return false
    let b = s.shards[k].base
    var cur = loadU32Acquire(b, ShOffFlags)
    while (cur and ShFlagDrained) == 0'u32:
      if casU32(b, ShOffFlags, cur, cur or ShFlagDrained): return true
    true

  proc retireShard*[K](s: var ShmGSetT[K]; k: int): bool {.discardable.} =
    ## Unlink a DRAINED shard's file. A process that already mapped it keeps a
    ## valid mapping (POSIX inode refcounting) whose content is a subset of a
    ## newer shard, so continuing to read it is harmless — no RCU grace period
    ## and no reader-epoch table is needed. Refuses shard0 and a non-drained
    ## shard. Idempotent: retiring an already-retired shard succeeds.
    ##
    ## The drained flag is read from the shard's OWN header here rather than via
    ## `shardIsDrained`. That predicate answers "may a reader skip this?", for
    ## which treating an unopenable shard as skippable is right. Unlinking is
    ## irreversible and needs the opposite default: `openShard` returns false for
    ## a missing file, a truncated file, an `open` failure, and a mapping or
    ## key-format-version mismatch alike, so a shard that merely could not be
    ## MAPPED must never be mistaken for one that was drained. Only a header we
    ## actually read may authorise the unlink.
    if not s.available or k <= 0: return false
    if s.knownRetired(k): return true         # already retired, known absent
    let path = shardPath(s, k)
    if not fileExists(path): return true      # already retired
    if not openShard(s, k, patient = false): return false
    if not s.shards[k].isDrained: return false
    try:
      removeFile(path)
      true
    except CatchableError:
      false

  proc assertNoAbsolutePointers*[K](s: var ShmGSetT[K]) =
    ## DEBUG (verification obligation (b)): assert every stored slot value is an
    ## in-shard OFFSET, never an absolute pointer into the mapping. A leaked
    ## absolute pointer would either fall inside the mapping's address window
    ## `[base, base+size)` or exceed the shard size; either is a
    ## position-independence bug that would fault at a different mmap base.
    let gen = currentGeneration(s)
    let maxK = discoverMaxShard(s)
    for k in 0 .. maxK:
      if not openShard(s, k, patient = false): continue
      let sm = s.shards[k]
      let lo = cast[uint](sm.base)
      let hi = lo + uint(sm.size)
      for idx in 0 ..< sm.cap:
        let entry = loadU64Acquire(sm.base, sm.slotsOff + idx * SlotSize)
        if not slotIsLive(entry, gen): continue
        let off = uint64(slotEntryOff(entry))
        doAssert off < uint64(sm.size),
          "slot entry " & $off & " is not an in-shard offset (>= size " &
          $sm.size & "): absolute-pointer leak"
        let a = uint(off)
        doAssert not (a >= lo and a < hi),
          "stored slot value falls inside the mapping window: absolute pointer"
        let rlen = int(loadU32Acquire(sm.base, int(off) + ArenaRecLen))
        doAssert int(off) + ArenaRecHdr + rlen <= sm.size,
          "arena record overruns the shard (torn/corrupt offset)"

  proc shards0Base*[K](s: ShmGSetT[K]): pointer =
    ## The mapped base address of shard0 in THIS process (for the
    ## position-independence test, which asserts two processes/mappings observe
    ## the same set at DIFFERENT bases — no absolute pointer may live in the
    ## segment). Returns nil if unmapped.
    if s.shards.len > 0: cast[pointer](s.shards[0].base) else: nil

  # --- reaper (cross-restart GC, README "The reaper") ------------------------

  proc readAnchorRunId(anchor: string;
      held = InvalidShmFile): tuple[fromHeader: bool; runId: string] =
    ## Read a chain's RUN IDENTITY out of shard0's header with a plain bounded
    ## `read` — nothing is mapped and no field is trusted. The reaper points this
    ## at whatever files it finds in a shared directory, which include legacy
    ## (rev-1) chains, chains of another key discipline, truncated leftovers
    ## and files that are not shards at all, so every one of those must read as
    ## "no header identity" rather than as arbitrary bytes.
    ##
    ## The key-discipline version word is deliberately NOT checked: the runId
    ## field sits at a fixed offset in the shared header layout, so the reaper
    ## stays key-discipline agnostic and can attribute a chain written under any
    ## policy.
    ##
    ## `held` is an ALREADY-OPEN descriptor for this same anchor, and passing it
    ## is not an optimisation — it is required for correctness where the caller
    ## holds the exclusive lock. The reaper opens shard0, takes
    ## `tryLockExclusive` on it, and only then asks for the identity. POSIX
    ## `flock` is ADVISORY, so re-opening the file and reading it a second time
    ## works there; `LockFileEx` is MANDATORY, so on Win32 that second read is
    ## refused with ERROR_LOCK_VIOLATION and the whole header comes back empty.
    ## The symptom was not an error anywhere: `fromHeader` went false and every
    ## reaped segment was attributed to the NAME's opaque `chainSeq` instead of
    ## its real runId — reported as `runId was 1` where `runA` was expected.
    ## Reading through the descriptor that already holds the lock is correct on
    ## both platforms and does one less `open` besides.
    result = (false, "")
    let own = not held.isValid
    let fd = if own: openReadOnly(anchor) else: held
    if not fd.isValid: return
    if not own and not seekToStart(fd): return
    var buf: array[ShardHeaderSize, byte]
    var got = 0
    while got < ShardHeaderSize:
      let n = readSome(fd, addr buf[got], ShardHeaderSize - got)
      if n <= 0: break
      got += n
    if own: closeFile(fd)
    if got < ShardHeaderSize: return       # too small to carry a header
    var magic: uint64
    copyMem(addr magic, addr buf[ShOffMagic], 8)
    if magic != ShmGSetMagic: return       # legacy layout, or not a shard
    # The identity lives in the slot the CURRENT generation selects, so a chain
    # that has been RECYCLED reports the run it was re-stamped for, not the one
    # it was created for. Reading the wrong slot would report the previous
    # action's identity — the same misattribution the header move was for.
    var gen: uint64
    copyMem(addr gen, addr buf[ShOffGeneration], 8)
    if gen == GenerationNone: return       # never published: no identity
    let slot = ShOffRunIdSlots + int(gen and 1'u64) * RunIdSlotBytes
    var rawLen: uint32
    copyMem(addr rawLen, addr buf[slot], 4)
    let n = int(rawLen)
    if n > RunIdMaxBytes: return           # corrupt length: no identity
    result.fromHeader = true
    if n > 0:
      result.runId = newString(n)
      copyMem(addr result.runId[0], addr buf[slot + RunIdSlotHdr], n)

  proc reapStaleSegmentsDetailed*(dir, appId: string): seq[ReapedSegment] =
    ## `reapStaleSegments` with the ATTRIBUTION kept: one `ReapedSegment` per
    ## chain collected, in the order they were collected.
    ##
    ## Scoping and staleness come from the anchor NAME
    ## (`{appId}~{chainSeq}.{boot}.{pid}.shard0`), which is all the name carries.
    ## IDENTITY comes from shard0's HEADER, read before anything is unlinked. The
    ## two are deliberately separate: a chain that is recycled and re-stamped
    ## keeps its name, so a name-derived runId would be stale, and a name-derived
    ## runId cannot exist at all for a current chain.
    ##
    ## Only anchors tagged with `appId` are considered; segments of any OTHER
    ## appId are IGNORED entirely — never reaped, never even liveness-checked —
    ## so one app cannot reap another's live/crashed segments and cross-app pid
    ## reuse cannot misfire. WITHIN the matching appId the staleness rule is
    ## unchanged: reap the whole chain when boot != currentBoot (survived a
    ## reboot ⇒ pids meaningless) OR the owner pid is dead on the current boot. A
    ## live-owner run is left alone. An exclusive non-blocking whole-file lock on
    ## shard0 (`flock(LOCK_EX|LOCK_NB)`, `LockFileEx` on Win32) guards
    ## a run that is just starting.
    ##
    ## MIGRATION: a chain written under the revision-1 naming
    ## (`{appId}~{runId}.{boot}.{pid}`) has the same component SHAPE, so it is
    ## scoped, judged and COLLECTED by exactly this rule — never skipped and left
    ## to leak. It cannot be attached any more (its header magic is the old
    ## layout), so being collected once stale is the only outcome that does not
    ## leak it. Its `runIdFromHeader` is false and its `runId` is the one the old
    ## NAME carried, which is the only place a legacy chain has it.
    if not validAppId(appId): return @[]
    let cur = bootId()
    var anchors: seq[string]
    try:
      for _, p in walkDir(dir):
        if extractFilename(p).endsWith(".shard0"): anchors.add p
    except CatchableError: return @[]
    for anchor in anchors:
      let name = extractFilename(anchor)
      let stem = name[0 ..< name.len - ".shard0".len]  # appId~chainSeq.boot.pid
      let sep = stem.find(AppIdSep)                    # first '~' ends the appId
      if sep < 0: continue                             # untagged / foreign anchor
      if stem[0 ..< sep] != appId: continue            # another app: leave alone
      let rest = stem[sep + 1 .. ^1]                   # chainSeq.boot.pid
      let parts = rest.rsplit('.', 2)                  # [chainSeq, boot, pid]
      if parts.len != 3: continue
      var boot, pid: uint64
      try:
        boot = parseBiggestUInt(parts[1]); pid = parseBiggestUInt(parts[2])
      except ValueError: continue
      let stale = (boot != cur) or (not pidAlive(pid))
      if not stale: continue
      # Guard against reaping a run that is just starting.
      let fd = openReadWrite(anchor)
      if fd.isValid:
        let locked = tryLockExclusive(fd)
        if not locked:
          closeFile(fd); continue     # someone holds it: leave it
      # Attribute BEFORE unlinking — the identity lives in the file.
      let ident = readAnchorRunId(anchor, fd)
      var seg = ReapedSegment(anchor: anchor, boot: boot, ownerPid: pid,
        runIdFromHeader: ident.fromHeader,
        runId: (if ident.fromHeader: ident.runId else: parts[0]))
      let base = dir / stem                # dir/{appId}~{chainSeq}.{boot}.{pid}
      var k = 0
      while true:
        let sp = base & ".shard" & $k
        if not fileExists(sp): break
        try:
          removeFile(sp); inc seg.filesRemoved
        except CatchableError: discard
        inc k
      if fd.isValid: closeFile(fd)
      result.add seg

  proc reapStaleSegments*(dir, appId: string): int =
    ## Cross-restart GC SCOPED TO ONE appId; returns the number of shard FILES
    ## removed. See `reapStaleSegmentsDetailed` for the rule and for the
    ## per-chain attribution.
    for seg in reapStaleSegmentsDetailed(dir, appId): result += seg.filesRemoved

else:
  # --- portable no-op arm ---------------------------------------------------
  type
    ShmGSetT*[K] = object
      available*: bool
      dir*: string
      path0*: string
    ShmGSet* = ShmGSetT[IdentityKey]
    ElemView* = object
      data*: ptr UncheckedArray[byte]
      len*: int
      shardIndex*: int
      slotIndex*: int

  template bytes*(v: ElemView): openArray[byte] =
    v.data.toOpenArray(0, v.len - 1)
  proc toBytesSeq*(v: ElemView): seq[byte] = @[]

  proc bootId*(): uint64 = 1'u64
  proc shardBasePrefix*(dir, appId: string;
      chainSeq, boot, ownerPid: uint64): string =
    dir & "/" & appId & "~" & $chainSeq & "." & $boot & "." & $ownerPid
  proc createSetT*[K](dir, appId, runId: string; keyPolicy: typedesc[K];
      shard0Cap = 1024; shard0ArenaCap = 256 * 1024;
      chainBudgetBytes = 0'u64): ShmGSetT[K] =
    ShmGSetT[K](available: false, dir: dir)
  proc createSet*(dir, appId, runId: string; shard0Cap = 1024;
      shard0ArenaCap = 256 * 1024; chainBudgetBytes = 0'u64): ShmGSet =
    ShmGSet(available: false, dir: dir)
  proc attachSetT*[K](path0: string; keyPolicy: typedesc[K]): ShmGSetT[K] =
    ShmGSetT[K](available: false, path0: path0)
  proc attachSet*(path0: string): ShmGSet =
    ShmGSet(available: false, path0: path0)
  proc attachFailure*[K](s: ShmGSetT[K]): AttachFailure = afMissing
  proc detach*[K](s: var ShmGSetT[K]) = discard
  proc elementKeyHash*[K](s: ShmGSetT[K]; blob: openArray[byte]): uint64 = 0
  proc insert*[K](s: var ShmGSetT[K]; blob: openArray[byte]): InsertStatus =
    isUnavailable
  proc insertIfConsumerAlive*[K](s: var ShmGSetT[K]; blob: openArray[byte];
      consumerGone: var bool): InsertStatus =
    consumerGone = false
    isUnavailable
  proc insertNoGrow*[K](s: var ShmGSetT[K]; blob: openArray[byte]): InsertStatus =
    isUnavailable
  proc insertNoGrowIfConsumerAlive*[K](s: var ShmGSetT[K];
      blob: openArray[byte]; consumerGone: var bool): InsertStatus =
    consumerGone = false
    isUnavailable
  proc contains*[K](s: var ShmGSetT[K]; blob: openArray[byte]): bool = false
  iterator withPrimaryKeyHash*[K](s: var ShmGSetT[K]; keyHash: uint64): ElemView =
    discard
  iterator withPrimaryKey*[K](s: var ShmGSetT[K];
      key: openArray[byte]): ElemView = discard
  iterator shardElements*[K](s: var ShmGSetT[K]; k: int): ElemView = discard
  proc controlWord*[K](s: var ShmGSetT[K]; i: int): uint64 = 0
  proc controlWordFetchAdd*[K](s: var ShmGSetT[K]; i: int; d: uint64): uint64 = 0
  proc controlWordBumpTo*[K](s: var ShmGSetT[K]; i: int; target: uint64): uint64 = 0
  iterator items*[K](s: var ShmGSetT[K]): seq[byte] = discard
  proc snapshot*[K](s: var ShmGSetT[K]): seq[seq[byte]] = @[]
  proc shardCount*[K](s: var ShmGSetT[K]): int = 0
  proc insertShardIndex*[K](s: var ShmGSetT[K]): int = -1
  proc claimedSlots*[K](s: var ShmGSetT[K]): uint64 = 0
  proc growthFailures*[K](s: var ShmGSetT[K]): uint64 = 0
  proc chainBudgetBytes*[K](s: var ShmGSetT[K]): uint64 = 0
  proc markConsumerGone*[K](s: var ShmGSetT[K]) = discard
  proc markChainRetired*[K](s: var ShmGSetT[K]) = discard
  proc chainRetired*[K](s: ShmGSetT[K]): bool = false
  proc lockChain*(path0: string): int = -1
  proc unlockChain*(f: int) = discard
  proc runId*[K](s: ShmGSetT[K]): string = ""
  proc consumerAlive*[K](s: ShmGSetT[K]): bool = false
  proc generation*[K](s: ShmGSetT[K]): uint64 = GenerationNone
  proc attachedProducers*[K](s: ShmGSetT[K]): int = 0
  proc untrackedProducers*[K](s: ShmGSetT[K]): int = 0
  proc producerAttaches*[K](s: ShmGSetT[K]): uint64 = 0
  proc collectFinal*[K](s: var ShmGSetT[K]; bound: Duration): FinalUnion =
    FinalUnion(complete: false)
  proc shardLayoutRevision*(path: string): int = -1
  proc reset*[K](s: var ShmGSetT[K]; runId: string): ResetStatus = rsUnavailable
  proc shardIsDrained*[K](s: var ShmGSetT[K]; k: int): bool = false
  proc markShardDrained*[K](s: var ShmGSetT[K]; k: int): bool {.discardable.} = false
  proc retireShard*[K](s: var ShmGSetT[K]; k: int): bool {.discardable.} = false
  proc assertNoAbsolutePointers*[K](s: var ShmGSetT[K]) = discard
  proc shards0Base*[K](s: ShmGSetT[K]): pointer = nil
  proc reapStaleSegmentsDetailed*(dir, appId: string): seq[ReapedSegment] = @[]
  proc reapStaleSegments*(dir, appId: string): int = 0

include shm_gset/generation_publisher_impl
