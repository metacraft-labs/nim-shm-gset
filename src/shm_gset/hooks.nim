## Deterministic schedule-hook seams for `nim-shm-gset` (verification
## obligation (c), README "Verification obligations").
##
## Every concurrency-sensitive site in the set (slot-claim CAS, arena-offset
## publish, shard-link publish, chain-count bump) calls `scheduleHook(point)`.
## In a normal build the hook is a **compile-time no-op** (the call folds away),
## so it costs nothing on the hot path. Under `-d:shmGSetScheduleHooks` a test can
## install a callback that yields / sleeps / coordinates at a chosen point to
## drive a specific interleaving deterministically — this is the scaffolding the
## adversarial-interleaving regression tests build on, landed together with the
## structure so the verification harness is not a retrofit.
##
## The hook is a plain thread-local proc pointer, so it works for the in-process
## thread harness (TSAN / deterministic scheduling). It deliberately does NOT
## reach across a process boundary — cross-process interleaving is driven by the
## kill-injection / delay-injection harness, not by this callback.

type
  SchedulePoint* = enum
    ## The publishing / CAS sites a test may intercept. Kept stable so a test
    ## refers to a point by name, not by ordinal.
    spBeforeSlotCas       ## about to CAS an empty slot 0 -> element-offset
    spAfterSlotCas        ## just after the slot-claim CAS (won or lost)
    spBeforeArenaPublish  ## element bytes written; about to make the arena
                          ## record reachable via the slot
    spBeforeShardLink     ## new shard file initialised; about to link it into
                          ## the run directory under its final name
    spAfterShardLink      ## shard file linked; about to bump the chain count
    spBeforeChainBump     ## about to CAS shard0.chainCount n -> n+1
    spBeforeArenaReserve  ## about to CAS the generation-stamped arena bump
                          ## pointer (reserve or rebase)
    # --- reset / recycling publish points ---
    # These four bracket the ONLY writes `reset` performs, in the order it
    # performs them, so a kill-injection harness can crash a host at each and
    # assert the chain reads as fully-old or fully-new — never half-reset.
    spBeforeRunIdStamp    ## about to stamp the NEXT generation's runId slot
    spBeforeLivenessRearm ## runId stamped; about to re-arm the consumer token
    spBeforeGenerationPublish ## everything staged; about to release-store the
                          ## new generation — the atomic commit point
    spAfterGenerationPublish  ## committed; about to drop the reset seal
    # --- read-path cost seam ---
    # Not a publish point: a COUNTER seam. It fires immediately before every
    # filesystem call `openShard` issues for a shard this handle has not
    # mapped (the existence probe, the size read, the open), so a test can
    # count the syscalls a reader walk costs without strace. Appended at the
    # end so every earlier point keeps its ordinal.
    spShardFileProbe      ## about to issue a filesystem call for a shard file
                          ## this handle has not mapped
    # --- producer-registry seam ---
    # Fires in an ATTACHER's dead-entry scan (`reclaimDeadProducers`, run when
    # the registry looks full), after it judged an entry's pid dead and before
    # its CAS clears the entry. It is how a test pauses a scanner between the
    # judgement and the clear, and so how pid reuse inside that window is
    # driven deterministically. Appended so every earlier point keeps its
    # ordinal.
    spBeforeDeadProducerClear ## a registry entry's pid was judged dead; about
                              ## to CAS the entry to 0
    # --- chain-lock seam ---
    # Fires in growth while the grower HOLDS the chain lock and has re-read the
    # chain as not retired, just before the link. It is how a test holds a
    # grower inside the lock while the owner tries to retire the chain.
    # Appended so every earlier point keeps its ordinal.
    spChainLockedBeforeLink   ## chain lock held, chain not retired; about to
                              ## link the new shard
    # Fires in growth after the grower OPENED its chain-lock descriptor on
    # shard0 and before it waits for the lock. A grower parked here across a
    # retirement holds a descriptor of the anchor the retirement unlinks, so
    # it takes the lock on that inode afterwards and must find the retired
    # mark there, since the anchor's absence no longer tells it anything.
    # Appended so every earlier point keeps its ordinal.
    spChainLockOpened         ## chain-lock descriptor open; about to wait for
                              ## the lock
    # --- final-union drain seam ---
    # Fires in `collectFinal`'s drain, each time it finds a live producer or
    # an insert in flight and is about to wait. It is how a test releases a
    # paused insert exactly while the consumer is waiting for it. Appended so
    # every earlier point keeps its ordinal.
    spFinalDrainPoll      ## admission is closed and the chain is not yet
                          ## quiescent; about to wait and look again
    # --- admission seam ---
    # Fires in an insert that found an empty slot, right after it raised the
    # chain's in-flight count and before the insert reads the
    # consumer-liveness token. It is how a test takes the final union exactly
    # between the two halves of the producer's side of the handshake.
    # Appended so every earlier point keeps its ordinal.
    spAfterInFlightRaise  ## counted in flight; about to read the liveness
                          ## token, then to write
    # --- generation seams ---
    # Fire in an insert that found an empty slot under the generation it read:
    # before it raises the in-flight count, and after its arena reserve has
    # succeeded but before it writes the record. They are how a test holds an
    # insert across a recycle of the chain at the two points where it has not
    # yet been counted, and where it owns arena bytes it has not yet written.
    # Appended so every earlier point keeps its ordinal.
    spBeforeInFlightRaise ## found an empty slot; not yet counted in flight
    spAfterArenaReserve   ## arena bytes reserved; record not yet written
    # --- admitted seam ---
    # Fires in a write step that the admission check has let through: counted
    # in flight, the liveness token read and found live, nothing written yet.
    # It is how a test holds an admitted write (a slot claim or a loss marker)
    # while the consumer closes and drains, now that every insert form reads
    # the token. Appended so every earlier point keeps its ordinal.
    spAfterAdmission      ## admitted: counted and checked; about to write

  ScheduleHook* = proc (point: SchedulePoint) {.gcsafe, raises: [].}

when defined(shmGSetScheduleHooks):
  var activeHook {.threadvar.}: ScheduleHook

  proc setScheduleHook*(h: ScheduleHook) =
    ## Install (or clear, with `nil`) the current thread's schedule hook. Only
    ## available under `-d:shmGSetScheduleHooks`.
    activeHook = h

  proc scheduleHook*(point: SchedulePoint) {.inline.} =
    let h = activeHook
    if h != nil:
      h(point)

  const scheduleHooksEnabled* = true
else:
  proc scheduleHook*(point: SchedulePoint) {.inline.} = discard
    ## Compile-time no-op: the call is erased in a normal build.

  const scheduleHooksEnabled* = false
