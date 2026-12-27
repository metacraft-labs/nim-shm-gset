## The union that is evidence: `collectFinal` and the admission handshake
## behind it (README "The final union").
##
## A walk of `items` is not the final union while a producer is still attached:
## the producer can publish into a slot the walk has already passed, its `emit`
## returns `emInserted`, and the element is in no union and in no counter. LF-1
## allows an element to be missing from the union only with an explicit loss
## marker. So the host takes the union with `collectFinal`: close admission,
## drain (no live producer in the registry, no insert in flight), then walk;
## `complete = false` when the drain did not finish within its bound, and the
## caller grades that evidence incomplete.
##
## Every race here is driven deterministically through the schedule hooks: an
## insert is paused after it was admitted and before it publishes (or between
## its in-flight raise and its read of the liveness token), and the consumer
## takes the final union inside the pause. The producer is in-process where
## the property is about the chain, and a forked child where it is about a
## producer the registry does not show. Several cases insert through the
## CONSUMER's own handle, which is not in the producer registry, so the chain's
## in-flight count is the only thing that can hold the drain there.

when not defined(shmGSetScheduleHooks):
  {.error: "build this file with -d:shmGSetScheduleHooks: every case pauses " &
    "an insert or a drain through the schedule hooks".}

import std/[monotimes, os, sets, times, unittest]
import shm_gset
import shm_gset/transport
import ./xproc

var tmpCtr = 0
proc freshDir(tag: string): string = freshTestDir("shmgset-final", tag, tmpCtr)

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(c)

proc strOf(b: seq[byte]): string =
  result = newString(b.len)
  for i in 0 ..< b.len: result[i] = char(b[i])

const
  lateCap = 1024
  lateDeps = 100
  late = "late/dep"

let drainBound = initDuration(milliseconds = 200)

proc depNames(): seq[string] =
  for j in 0 ..< lateDeps: result.add "edge/dep-" & $j

proc namesOf(u: FinalUnion): HashSet[string] =
  for e in u.elements: result.incl strOf(e)

proc namesOf[K](s: var ShmGSetT[K]): HashSet[string] =
  for e in s.items: result.incl strOf(e)

# --- a key policy that runs code inside the probe ---------------------------
#
# `identityEq` is reached only when the probe meets a live slot whose stored
# fingerprint matches, i.e. on a DUPLICATE. Overriding it gives a seam inside a
# duplicate insert that the library itself does not have.

type ProbeHookKey* = object

var gOnIdentityEq: proc () {.nimcall, gcsafe, raises: [].}

proc identityEq*(_: typedesc[ProbeHookKey];
    stored, probe: openArray[byte]): bool =
  if gOnIdentityEq != nil:
    let f = gOnIdentityEq
    gOnIdentityEq = nil
    f()
  identityEq(IdentityKey, stored, probe)

var gDupSet: ptr ShmGSetT[ProbeHookKey]
var gDupUnion: FinalUnion

proc dupFinalUnion() {.nimcall, gcsafe, raises: [].} =
  ## Run from inside the duplicate's probe: take the final union.
  {.cast(gcsafe).}:
    try:
      gDupUnion = gDupSet[].collectFinal(initDuration(seconds = 5))
    except CatchableError:
      discard

proc growthPoint(dir: string; cap, arenaCap: int): int =
  ## How many distinct `fill/<i>` elements a fresh chain of this shape holds
  ## before the insert that grows it: inserts 0 ..< result fit in shard0, and
  ## insert `result` grows the chain.
  var s = createSet(dir, "edge", "run", shard0Cap = cap, shard0ArenaCap = arenaCap)
  doAssert s.available
  var i = 0
  while s.shardCount == 1 and i < 10_000:
    doAssert s.insert(bytesOf("fill/" & $i)) == isInserted
    inc i
  s.detach()
  removeDir(dir)
  i - 1

# --- child roles (see tests/xproc.nim) --------------------------------------

# A producer handle the CHILD inherits across `fork` and never re-attaches, so
# the chain's registry has no entry for the child.
var gInherited: SetProducer
var gInheritedCore: ShmGSet
var gPausedFile: string
var gReleaseWaitFile: string
var gChildPaused: bool
var gPausePoint = spBeforeSlotCas

proc pauseUntilReleased(p: SchedulePoint) {.gcsafe, raises: [].} =
  ## Once, at `gPausePoint` (by default the slot claim: counted in flight,
  ## record written, not yet published): say so, then wait (up to 10 s) for
  ## the release.
  if p == gPausePoint and not gChildPaused:
    gChildPaused = true
    {.cast(gcsafe).}:
      try:
        writeFile(gPausedFile, "")
        var waited = 0
        while not fileExists(gReleaseWaitFile) and waited < 10_000:
          sleep(1); inc waited
      except CatchableError:
        discard

proc inheritedInFlightEmit(args: seq[string]) =
  ## POSIX fork only: insert `args[3]` through the INHERITED handle with
  ## `emit` (`args[2]` == "emit") or `emitNoGrow` ("noGrow"), paused before its
  ## slot claim until `args[1]` appears; 0 when it returned emInserted. A
  ## parent that never releases it kills it inside the pause.
  gPausedFile = args[0]
  gReleaseWaitFile = args[1]
  setScheduleHook(pauseUntilReleased)
  let st = if args[2] == "noGrow": gInherited.emitNoGrow(bytesOf(args[3]))
           else: gInherited.emit(bytesOf(args[3]))
  setScheduleHook(nil)
  exitChild(if st == emInserted: 0 else: 10 + ord(st))

registerChildRole("inheritedInFlightEmit", inheritedInFlightEmit)

proc inheritedLossMarker(args: seq[string]) =
  ## POSIX fork only: `insertNoGrow` `args[2]` through the INHERITED core
  ## handle into a shard0 whose table is full, paused once its loss marker
  ## is admitted (counted in flight, token read and live, nothing bumped yet)
  ## until `args[1]` appears; 0 when it returned isSaturated.
  gPausedFile = args[0]
  gReleaseWaitFile = args[1]
  gPausePoint = spAfterAdmission
  setScheduleHook(pauseUntilReleased)
  let st = gInheritedCore.insertNoGrow(bytesOf(args[2]))
  setScheduleHook(nil)
  exitChild(if st == isSaturated: 0 else: 10 + ord(st))

registerChildRole("inheritedLossMarker", inheritedLossMarker)

proc inheritedStaleEmit(args: seq[string]) =
  ## POSIX fork only: `emit` `args[3]` through the INHERITED handle, paused at
  ## the seam `args[2]` names until `args[1]` appears: "beforeRaise" (the
  ## generation and the token read, not yet counted in flight),
  ## "beforeReserve" (admitted and counted, about to reserve) or
  ## "afterReserve" (arena bytes reserved, record not yet written). Exits 0 on
  ## emInserted, `10 + ord(status)` otherwise.
  gPausedFile = args[0]
  gReleaseWaitFile = args[1]
  gPausePoint =
    case args[2]
    of "beforeRaise": spBeforeInFlightRaise
    of "beforeReserve": spBeforeArenaReserve
    else: spAfterArenaReserve
  setScheduleHook(pauseUntilReleased)
  let st = gInherited.emit(bytesOf(args[3]))
  setScheduleHook(nil)
  exitChild(if st == emInserted: 0 else: 10 + ord(st))

registerChildRole("inheritedStaleEmit", inheritedStaleEmit)

proc inheritedCoreAfterClose(args: seq[string]) =
  ## POSIX fork only: wait (up to 10 s) until `args[0]` appears, then insert
  ## `args[2]` through the INHERITED core handle with `insert` (`args[1]` ==
  ## "insert") or `insertNoGrow` ("noGrow"). 0 when it was refused
  ## (`isUnavailable`), `10 + ord(status)` otherwise, and 9 when the file
  ## never appeared (a fixture failure, not a verdict on the insert).
  var waited = 0
  while not fileExists(args[0]) and waited < 10_000:
    sleep(1); inc waited
  if not fileExists(args[0]): exitChild(9)
  let st = if args[1] == "noGrow": gInheritedCore.insertNoGrow(bytesOf(args[2]))
           else: gInheritedCore.insert(bytesOf(args[2]))
  exitChild(if st == isUnavailable: 0 else: 10 + ord(st))

registerChildRole("inheritedCoreAfterClose", inheritedCoreAfterClose)
xprocChildEntry()

# --- hooks the consumer side runs -------------------------------------------

# The consumer side of an in-process race: take the final union from inside
# the producer's paused insert, at the `gAtPoint` firing number `gAtFiring`.
var gFinalHost: ptr SetHost
var gFinalCore: ptr ShmGSet
var gFinalUnion: FinalUnion
var gFinalTaken: bool
var gAtPoint: SchedulePoint
var gAtFiring: int
var gFirings: int

proc finalUnionAt(p: SchedulePoint) {.gcsafe, raises: [].} =
  if p != gAtPoint or gFinalTaken: return
  inc gFirings
  if gFirings < gAtFiring: return
  gFinalTaken = true
  {.cast(gcsafe).}:
    try:
      gFinalUnion =
        if gFinalHost != nil: gFinalHost[].collectFinal(drainBound)
        else: gFinalCore[].collectFinal(drainBound)
    except CatchableError:
      discard

proc armFinalUnion(host: ptr SetHost; core: ptr ShmGSet; at: SchedulePoint;
    firing = 1) =
  gFinalHost = host
  gFinalCore = core
  gFinalUnion = FinalUnion()
  gFinalTaken = false
  gAtPoint = at
  gAtFiring = firing
  gFirings = 0
  setScheduleHook(finalUnionAt)

# The parent side of the cross-process cases: the drain releases the paused
# child the first time it has to wait.
var gReleaseFile: string
var gDrainPolled: bool

proc releaseChildOnDrainPoll(p: SchedulePoint) {.gcsafe, raises: [].} =
  if p == spFinalDrainPoll and not gDrainPolled:
    gDrainPolled = true
    {.cast(gcsafe).}:
      try:
        writeFile(gReleaseFile, "")
      except CatchableError:
        discard

# The producer side of the in-drain refusal case: the first time the drain has
# to wait, emit once (refused) and detach, as a producer that is finishing
# while the host closes would.
var gDrainProducer: SetProducer
var gDrainEmitStatus: EmitStatus
var gDrainEmitDone: bool

proc emitAndDetachOnDrainPoll(p: SchedulePoint) {.gcsafe, raises: [].} =
  if p == spFinalDrainPoll and not gDrainEmitDone:
    gDrainEmitDone = true
    {.cast(gcsafe).}:
      gDrainEmitStatus = gDrainProducer.emit(bytesOf("refused/in/drain"))
      gDrainProducer.detach()

proc waitForFile(path: string): bool =
  var waitedMs = 0
  while not fileExists(path) and waitedMs < 10_000:
    sleep(1); inc waitedMs
  fileExists(path)

suite "the final union and a producer that is still attached (LF-1)":
  test "an element emitted before the final read is in the union":
    # CONTROL: the same chain and elements, every one emitted and the producer
    # detached before the consumer takes the final union. The drain finishes,
    # so the union is complete and holds all of them: the case below fails for
    # the timing, not for the element or the fixture.
    let dir = freshDir("before")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var pr = attachProducer(host.path0)
    check pr.available
    let deps = depNames()
    for d in deps: check pr.emit(bytesOf(d)) == emInserted
    check pr.emit(bytesOf(late)) == emInserted
    pr.detach()
    let final = host.collectFinal(drainBound)
    check final.complete
    let got = namesOf(final)
    check late in got
    check got.len == lateDeps + 1
    check host.growthFailures() == 0'u64
    host.finish()

  test "an insert that succeeds while the final union is read is in it or marks it incomplete":
    # The producer is still attached. Its emit of `late` is admitted while the
    # consumer is alive and paused just before it publishes; the consumer takes
    # the final union inside that pause, and then the emit publishes and
    # returns `emInserted`. Reading first and closing admission afterwards (a
    # bare `items` walk, then `finish`) returns a union without the element and
    # nothing that marks it incomplete. So does closing admission first and
    # reading without waiting, because this emit was admitted before the close.
    let dir = freshDir("during")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var pr = attachProducer(host.path0)
    check pr.available
    let deps = depNames()
    for d in deps: check pr.emit(bytesOf(d)) == emInserted
    armFinalUnion(addr host, nil, spBeforeSlotCas)
    let lateStatus = pr.emit(bytesOf(late))
    setScheduleHook(nil)
    # Fixture: the union was taken inside the emit, the emit was admitted, and
    # the element really is in the chain (a walk after the emit sees it).
    check gFinalTaken
    check lateStatus == emInserted
    var again = initHashSet[string]()
    for e in host.items: again.incl strOf(e)
    check late in again
    let got = namesOf(gFinalUnion)
    check (toHashSet(deps) - got).len == 0
    # LF-1: an element whose emit returned emInserted is in the union, or the
    # union is marked incomplete.
    check(late in got or not gFinalUnion.complete)
    # Admission stays closed: an emit that starts now is refused, a duplicate
    # of an element already present included.
    check pr.emit(bytesOf("after/the/final/union")) == emConsumerGone
    check pr.emit(bytesOf(deps[0])) == emConsumerGone
    pr.detach()
    host.finish()

  test "a producer still attached when the bound runs out leaves the union marked incomplete":
    # DRAIN TIMEOUT. Nothing is in flight, but the producer never detaches (a
    # descendant that outlives its tree), so the registry shows it alive for
    # the whole bound. The union still comes back, with every element, and it
    # says it is incomplete. Once the producer has gone the same call is
    # complete.
    let dir = freshDir("timeout")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var pr = attachProducer(host.path0)
    check pr.available
    let deps = depNames()
    for d in deps: check pr.emit(bytesOf(d)) == emInserted
    let t0 = getMonoTime()
    let final = host.collectFinal(drainBound)
    let waited = getMonoTime() - t0
    check not final.complete
    check waited >= drainBound
    check namesOf(final) == toHashSet(deps)
    check host.attachedProducers == 1
    pr.detach()
    let again = host.collectFinal(drainBound)
    check again.complete
    check namesOf(again) == toHashSet(deps)
    host.finish()

  test "an emit refused after the close leaves the union incomplete":
    # The producer is still attached when the bound runs out and emits on
    # both paths. Admission is closed, so both are refused, and both elements
    # are missing from every union of this generation: the next one, taken
    # once the producer has gone and with nothing in flight, says so.
    let dir = freshDir("refused")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var pr = attachProducer(host.path0)
    check pr.available
    let deps = depNames()
    for d in deps: check pr.emit(bytesOf(d)) == emInserted
    let final = host.collectFinal(drainBound)
    check not final.complete
    check pr.emit(bytesOf("after/the/bound")) == emConsumerGone
    check pr.emitNoGrow(bytesOf("after/the/bound/no-grow")) == emConsumerGone
    check host.attachedProducers == 1
    pr.detach()
    let again = host.collectFinal(drainBound)
    check not again.complete
    check namesOf(again) == toHashSet(deps)
    host.finish()

  test "an emit refused while the consumer drains makes that union incomplete":
    # The producer is attached when admission closes, so the drain waits for
    # it. From inside the wait it emits once more (refused: admission is
    # closed) and detaches. The drain then finishes, and the union it returns
    # must not call itself complete: the refused element is not in it.
    let dir = freshDir("refused-in-drain")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    gDrainProducer = attachProducer(host.path0)
    check gDrainProducer.available
    let deps = depNames()
    for d in deps: check gDrainProducer.emit(bytesOf(d)) == emInserted
    gDrainEmitStatus = emInserted
    gDrainEmitDone = false
    setScheduleHook(emitAndDetachOnDrainPoll)
    let final = host.collectFinal(initDuration(seconds = 10))
    setScheduleHook(nil)
    check gDrainEmitDone
    check gDrainEmitStatus == emConsumerGone
    check host.attachedProducers == 0
    check not final.complete
    check namesOf(final) == toHashSet(deps)
    host.finish()

  test "a retired chain's final union is not called complete":
    # Retirement unlinks the chain's files, and a walk skips a shard file that
    # is gone as if it had been flattened, so a union read after (or while)
    # the chain was retired is not evidence.
    let dir = freshDir("retired")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    var pr = attachProducer(host.path0)
    check pr.emit(bytesOf(late)) == emInserted
    pr.detach()
    let lock = lockChain(host.path0)
    host.markRetired()
    unlockChain(lock)
    let final = host.collectFinal(drainBound)
    check not final.complete
    host.finish()

  test "a chain with no live generation refuses the signal-safe emit as consumer-gone":
    # `emitNoGrow` reads a chain without a live generation as a gone
    # consumer, as `emit` and `consumerAlive` do.
    let dir = freshDir("no-generation")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    var pr = attachProducer(host.path0)
    host.forceGenerationForTest(GenerationNone)
    check pr.emit(bytesOf(late)) == emConsumerGone
    check pr.emitNoGrow(bytesOf(late)) == emConsumerGone
    pr.detach()
    host.finish()

  test "a bound too large to count in nanoseconds still closes, drains and returns":
    # A bound past what `inNanoseconds` can hold saturates instead of
    # overflowing after admission is already closed.
    let dir = freshDir("huge-bound")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    var pr = attachProducer(host.path0)
    check pr.emit(bytesOf(late)) == emInserted
    pr.detach()
    let final = host.collectFinal(initDuration(seconds = high(int64) div 2))
    check final.complete
    check namesOf(final) == toHashSet([late])
    let none = host.collectFinal(initDuration(seconds = -5))
    check none.complete                     # drained at once: nothing to wait for
    host.finish()

  for mode in ["emit", "noGrow"]:
    let name = "an insert in flight from a producer the registry does not show is waited for (" &
      mode & ")"
    when not defined(posix):
      notApplicableHere(name,
        "the producer is a forked child inserting through the handle it " &
        "INHERITED, so the registry has no entry for it and only the chain's " &
        "in-flight count shows its insert. A spawned Windows child shares no " &
        "handle with its parent and must attach, which registers it; the drain " &
        "then waits on the registry, which the timeout case covers.")
    else:
      test name:
        # The registry shows no live producer: the parent detached, and the
        # forked child never attached (it inserts through the handle it
        # inherited). The child's insert is admitted and paused before it
        # publishes, so only the in-flight count can hold the drain. The
        # drain releases the child the first time it waits, and must then see
        # the element. A drain that read only the registry would take the
        # union at once, call it complete, and miss the element the child
        # publishes after. `emitNoGrow` is the signal-safe path, counted the
        # same way.
        let dir = freshDir("inflight-" & mode)
        defer: removeDir(dir)
        var host = startHost(dir, "edge", shard0Cap = lateCap)
        check host.available
        gInherited = attachProducer(host.path0)
        check gInherited.available
        let deps = depNames()
        for d in deps: check gInherited.emit(bytesOf(d)) == emInserted
        let paused = dir / "child-paused"
        let release = dir / "child-release"
        var kid = startChild("inheritedInFlightEmit", paused, release, mode, late)
        check waitForFile(paused)            # the child is inside its insert
        gInherited.detach()
        check host.attachedProducers == 0    # nobody in the registry
        gReleaseFile = release
        gDrainPolled = false
        setScheduleHook(releaseChildOnDrainPoll)
        let final = host.collectFinal(initDuration(seconds = 10))
        setScheduleHook(nil)
        check waitChild(kid) == 0            # its insert returned emInserted
        check gDrainPolled                   # the drain had to wait for it
        check final.complete
        check late in namesOf(final)
        check namesOf(final).len == lateDeps + 1
        host.finish()

suite "admission: what the drain waits for, and what it refuses":
  test "a plain insert through the consumer's own handle is counted in flight":
    # The consumer's own handle is not in the producer registry, so only the
    # in-flight count can hold the drain. The plain `insert` is counted: a
    # final union taken while it is paused at its slot claim (admitted before
    # the close) is not complete. It then publishes, and the next union, with
    # nothing in flight, is complete and holds it.
    let dir = freshDir("own-plain")
    defer: removeDir(dir)
    var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
    check s.available
    for d in depNames(): check s.insert(bytesOf(d)) == isInserted
    check s.attachedProducers == 0
    armFinalUnion(nil, addr s, spBeforeSlotCas)
    let st = s.insert(bytesOf(late))
    setScheduleHook(nil)
    check gFinalTaken
    check st == isInserted
    check not gFinalUnion.complete
    check late notin namesOf(gFinalUnion)
    let again = s.collectFinal(drainBound)
    check again.complete
    check late in namesOf(again)
    s.detach()

  test "an admission-checked insert through the consumer's own handle is counted, and the next is refused":
    let dir = freshDir("own-checked")
    defer: removeDir(dir)
    var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
    check s.available
    for d in depNames(): check s.insert(bytesOf(d)) == isInserted
    armFinalUnion(nil, addr s, spBeforeSlotCas)
    var gone = true
    let st = s.insertIfConsumerAlive(bytesOf(late), gone)
    setScheduleHook(nil)
    # Admitted before the close, so it publishes, and the union taken inside
    # its pause says it is incomplete.
    check gFinalTaken
    check st == isInserted
    check not gone
    check not gFinalUnion.complete
    check late notin namesOf(gFinalUnion)
    # After the close: refused, both for a new element and for a duplicate.
    check s.insertIfConsumerAlive(bytesOf("after/the/close"), gone) == isUnavailable
    check gone
    gone = false
    check s.insertIfConsumerAlive(bytesOf(late), gone) == isUnavailable
    check gone
    check "after/the/close" notin namesOf(s)
    s.detach()

  test "a core insert that starts after the close is refused, a duplicate too":
    # README "The final union": every insert that starts after the close
    # fails, the core `insert` and `insertNoGrow` as well as `emit`. Each is
    # refused before it looks for its element, so a duplicate is refused too,
    # and each refusal is counted, so the next union is incomplete.
    let dir = freshDir("core-after-close")
    defer: removeDir(dir)
    var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
    check s.available
    for d in depNames(): check s.insert(bytesOf(d)) == isInserted
    var p = attachSet(s.path0)               # `insertNoGrow` needs a view
    check p.available
    check p.insertNoGrow(bytesOf("before/close")) == isInserted
    let final = s.collectFinal(drainBound)   # p is attached: incomplete
    check not final.complete
    check "before/close" in namesOf(final)
    check s.insert(bytesOf("after/close")) == isUnavailable
    check s.insert(bytesOf("edge/dep-0")) == isUnavailable       # a duplicate
    check p.insertNoGrow(bytesOf("after/close/noGrow")) == isUnavailable
    check p.insertNoGrow(bytesOf("before/close")) == isUnavailable # a duplicate
    check "after/close" notin namesOf(s)
    check "after/close/noGrow" notin namesOf(s)
    check s.admissionCountsForTest.refused == 4'u64
    p.detach()
    let again = s.collectFinal(drainBound)
    check not again.complete                 # the refusals are counted
    s.detach()

  test "a core insert reads the token after its in-flight raise":
    # The core forms' half of the handshake, closed at both sides of the
    # raise. The insert passes the pre-check (the consumer is live).
    # - Closed just BEFORE the raise: the drain finds nothing in flight and
    #   nobody in the registry, so its union is complete, and the insert must
    #   then be refused. Without a token read after the raise it would
    #   publish behind that complete union.
    # - Closed just AFTER the raise: the drain sees the raise (incomplete),
    #   and the insert must still be refused. An insert that read the token
    #   before raising would have read "alive" and would publish here.
    for at in [spBeforeInFlightRaise, spAfterInFlightRaise]:
      let dir = freshDir("core-seam-" & $at)
      defer: removeDir(dir)
      var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
      check s.available
      for d in depNames(): check s.insert(bytesOf(d)) == isInserted
      armFinalUnion(nil, addr s, at)
      let st = s.insert(bytesOf(late))
      setScheduleHook(nil)
      checkpoint "closed at " & $at
      check gFinalTaken
      check gFinalUnion.complete == (at == spBeforeInFlightRaise)
      check st == isUnavailable
      check late notin namesOf(gFinalUnion)
      check late notin namesOf(s)
      check s.admissionCountsForTest.inFlight == 0'u64
      check s.admissionCountsForTest.refused == 1'u64
      s.detach()

  test "a signal-safe core insert reads the token after its in-flight raise":
    # The same two seams for `insertNoGrow`, through an attached view (the
    # only handle that has its signal-safe mapping). The view is in the
    # registry, so the drain waits out its bound and the union is incomplete
    # either way; what matters is that the paused insert is then refused and
    # publishes nothing.
    for at in [spBeforeInFlightRaise, spAfterInFlightRaise]:
      let dir = freshDir("core-seam-nogrow-" & $at)
      defer: removeDir(dir)
      var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
      check s.available
      var p = attachSet(s.path0)
      check p.available
      for d in depNames(): check p.insertNoGrow(bytesOf(d)) == isInserted
      armFinalUnion(nil, addr s, at)
      let st = p.insertNoGrow(bytesOf(late))
      setScheduleHook(nil)
      checkpoint "closed at " & $at
      check gFinalTaken
      check not gFinalUnion.complete
      check st == isUnavailable
      check late notin namesOf(s)
      check s.admissionCountsForTest.inFlight == 0'u64
      check s.admissionCountsForTest.refused == 1'u64
      p.detach()
      s.detach()

  test "the liveness token is read after the in-flight raise, not before":
    # The seam between the producer's two accesses: the consumer closes and
    # drains exactly there. The drain sees the raise (incomplete), and the
    # insert, reading the token after it, sees the close and is refused. An
    # insert that read the token BEFORE raising would have read "alive" and
    # would publish here, behind a consumer that may have found the count
    # zero.
    let dir = freshDir("seam")
    defer: removeDir(dir)
    var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
    check s.available
    for d in depNames(): check s.insert(bytesOf(d)) == isInserted
    armFinalUnion(nil, addr s, spAfterInFlightRaise)
    var gone = false
    let st = s.insertIfConsumerAlive(bytesOf(late), gone)
    setScheduleHook(nil)
    check gFinalTaken
    check st == isUnavailable
    check gone
    check not gFinalUnion.complete         # the raise was seen
    check late notin namesOf(s)            # and nothing was published
    # The refusal lowered the count and was counted as a refusal: the next
    # union does not wait, and it is incomplete because `late` is missing.
    check s.admissionCountsForTest.inFlight == 0'u64
    check s.admissionCountsForTest.refused == 1'u64
    let t0 = getMonoTime()
    let again = s.collectFinal(drainBound)
    check getMonoTime() - t0 < drainBound
    check not again.complete
    s.detach()

  test "an insert that grows reads the token again before it claims in the new shard":
    # The first claim is admitted and finds shard0's arena full, so the insert
    # lowers its count and grows the chain. The consumer closes admission
    # before the retry claims in the new shard: the retry must read the token
    # again and be refused, not publish on the strength of the first check.
    # Fixture: a shard0 whose arena (512 bytes, ~21 records) runs out well
    # before its table reaches the load factor that grows it proactively
    # (32 of 64 slots), filled to one element short of the growth.
    let filled = growthPoint(freshDir("grow-retry-probe"), 64, 512)
    check filled > 0 and filled < 32
    let dir = freshDir("grow-retry")
    defer: removeDir(dir)
    var t = createSet(dir, "edge", "run", shard0Cap = 64, shard0ArenaCap = 512)
    check t.available
    for k in 0 ..< filled: check t.insert(bytesOf("fill/" & $k)) == isInserted
    check t.shardCount == 1
    # The first `spAfterInFlightRaise` is the claim in shard0 (the consumer is
    # alive then); the second is the retry in the grown shard.
    armFinalUnion(nil, addr t, spAfterInFlightRaise, firing = 2)
    var gone = false
    let st = t.insertIfConsumerAlive(bytesOf("fill/" & $filled), gone)
    setScheduleHook(nil)
    check gFinalTaken
    check t.shardCount == 2                # it did grow
    check st == isUnavailable
    check gone
    check ("fill/" & $filled) notin namesOf(t)
    check t.growthFailures() == 0'u64      # refused, not lost
    t.detach()

  test "a duplicate insert writes nothing and is not counted in flight":
    # The probe meets the element already present and returns without a
    # write. A final union taken inside that probe has nothing to wait for:
    # it is complete at once and holds the element. A drain that counted the
    # whole call would wait out the bound and call the union incomplete.
    let dir = freshDir("dup")
    defer: removeDir(dir)
    var s = createSetT(dir, "edge", "run", ProbeHookKey, shard0Cap = lateCap)
    check s.available
    check s.insert(bytesOf(late)) == isInserted
    gDupSet = addr s
    gDupUnion = FinalUnion()
    gOnIdentityEq = dupFinalUnion
    let t0 = getMonoTime()
    var gone = true
    let st = s.insertIfConsumerAlive(bytesOf(late), gone)
    let took = getMonoTime() - t0
    gOnIdentityEq = nil
    check st == isExists
    check not gone
    check gDupUnion.complete
    check late in namesOf(gDupUnion)
    check took < initDuration(seconds = 5)
    s.detach()

  test "a producer the registry could not record keeps the union incomplete":
    # One more producer than the registry holds: the last attach is counted
    # only in the overflow word, with no pid. With every recorded producer
    # gone, that count alone must hold the drain.
    let dir = freshDir("overflow")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var views: seq[ShmGSet]
    for _ in 0 .. MaxRegisteredProducers:
      views.add attachSet(host.path0)
      check views[^1].available
    check host.untrackedProducers == 1
    for k in 0 ..< MaxRegisteredProducers: views[k].detach()
    check host.attachedProducers == 1
    check host.untrackedProducers == 1
    let final = host.collectFinal(drainBound)
    check not final.complete
    views[MaxRegisteredProducers].detach()
    check host.attachedProducers == 0
    let again = host.collectFinal(drainBound)
    check again.complete
    host.finish()

  test "a final union asked of a producer view closes nothing":
    # Only the consumer closes admission. A producer view gets an empty,
    # incomplete result, and the chain keeps admitting.
    let dir = freshDir("producer-view")
    defer: removeDir(dir)
    var s = createSet(dir, "edge", "run", shard0Cap = lateCap)
    check s.available
    var p = attachSet(s.path0)
    check p.available
    var gone = false
    check p.insertIfConsumerAlive(bytesOf("before"), gone) == isInserted
    let u = p.collectFinal(drainBound)
    check not u.complete
    check u.elements.len == 0
    check p.consumerAlive
    check s.consumerAlive
    check p.insertIfConsumerAlive(bytesOf("after"), gone) == isInserted
    check not gone
    p.detach()
    let final = s.collectFinal(drainBound)
    check final.complete
    check namesOf(final) == toHashSet(["before", "after"])
    s.detach()

  for mode in ["insert", "noGrow"]:
    let name = "a forked child's core insert after the close is refused (" &
      mode & ")"
    when not defined(posix):
      notApplicableHere(name,
        "the producer is a forked child inserting through the core handle it " &
        "INHERITED, so the registry has no entry for it. A spawned Windows " &
        "child must attach, which registers it; the in-process cases cover " &
        "the refusal itself.")
    else:
      test name:
        # The registry is empty (the parent detached, and the child inserts
        # through the handle it inherited), so the drain finishes at once and
        # the union is complete. Only after that does the child insert. Before
        # the core forms read the liveness token, its insert returned
        # `isInserted` for an element the complete union lacked: the silent
        # drop LF-1 forbids, through the public core API. It must be refused,
        # and the refusal counted, so the next union says it is incomplete.
        let dir = freshDir("core-fork-" & mode)
        defer: removeDir(dir)
        var host = startHost(dir, "edge", shard0Cap = lateCap)
        check host.available
        gInheritedCore = attachSet(host.path0)
        check gInheritedCore.available
        let deps = depNames()
        for d in deps: check gInheritedCore.insert(bytesOf(d)) == isInserted
        let go = dir / "child-go"
        var kid = startChild("inheritedCoreAfterClose", go, mode, late)
        gInheritedCore.detach()
        check host.attachedProducers == 0    # nobody in the registry
        let final = host.collectFinal(drainBound)
        check final.complete
        check namesOf(final).len == lateDeps
        writeFile(go, "")                    # only now does the child insert
        check waitChild(kid) == 0            # PRIMARY: refused
        let again = host.collectFinal(drainBound)
        check late notin namesOf(again)
        check not again.complete             # the refusal is counted
        host.finish()

  when not defined(posix):
    notApplicableHere("a loss marker set while the consumer drains is counted in flight",
      "the producer is a forked child inserting through the handle it " &
      "INHERITED, so only the chain's in-flight count shows it.")
  else:
    test "a loss marker set while the consumer drains is counted in flight":
      # A producer that cannot place its element bumps the growth-failure
      # counter, and a consumer reads that counter AFTER the union. So the
      # bump is made inside the in-flight window: a drain that starts while it
      # is being made waits for it, and the counter read after the drain
      # includes it. The child's shard0 table is full and `insertNoGrow` never
      # grows, so its insert goes straight to the marker; it pauses once the
      # marker is admitted (before the close, so the token read found the
      # consumer live) and the drain releases it.
      let dir = freshDir("loss-marker")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = 64)
      check host.available
      gInheritedCore = attachSet(host.path0)
      check gInheritedCore.available
      var k = 0
      while true:
        let st = gInheritedCore.insertNoGrow(bytesOf("fill/" & $k))
        if st != isInserted: break
        inc k
      check k == 64                         # the table is full
      check host.growthFailures() == 1'u64  # the probe that found it full
      let paused = dir / "child-paused"
      let release = dir / "child-release"
      var kid = startChild("inheritedLossMarker", paused, release, "lost/dep")
      check waitForFile(paused)             # the child is inside its marker
      gInheritedCore.detach()
      check host.attachedProducers == 0
      gReleaseFile = release
      gDrainPolled = false
      setScheduleHook(releaseChildOnDrainPoll)
      let final = host.collectFinal(initDuration(seconds = 10))
      setScheduleHook(nil)
      check waitChild(kid) == 0             # it returned isSaturated
      check gDrainPolled                    # the drain had to wait for it
      check final.complete
      check host.growthFailures() == 2'u64  # and its marker is visible
      host.finish()

  when not defined(posix):
    notApplicableHere("a producer that dies in flight costs only the generation it died in",
      "the producer is a forked child killed inside an insert it makes " &
      "through the handle it INHERITED; a spawned Windows child must attach, " &
      "which registers it, and the registry, not the in-flight count, then " &
      "holds the drain.")
  else:
    test "a producer that dies in flight costs only the generation it died in":
      # A child killed between its in-flight raise and its lower leaves the
      # count raised for good. Under that generation every final union is
      # incomplete, which is the honest answer. After a recycle the count
      # reads as zero (it is stamped with the generation it was raised
      # under), so the chain's next action gets complete unions again.
      let dir = freshDir("dies-in-flight")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = lateCap)
      check host.available
      gInherited = attachProducer(host.path0)
      check gInherited.available
      check gInherited.emit(bytesOf("first/action")) == emInserted
      let paused = dir / "child-paused"
      let never = dir / "never-released"
      var kid = startChild("inheritedInFlightEmit", paused, never, "emit", late)
      check waitForFile(paused)
      gInherited.detach()
      killChild(kid)
      check waitChild(kid) == KilledExitStatus
      check host.attachedProducers == 0
      let stuck = host.collectFinal(drainBound)
      check not stuck.complete
      check host.reset("next") == rsReset
      let fresh = host.collectFinal(drainBound)
      check fresh.complete
      check fresh.elements.len == 0
      check host.reset("third") == rsReset
      var pr = attachProducer(host.path0)
      check pr.emit(bytesOf("next/action")) == emInserted
      pr.detach()
      let final = host.collectFinal(drainBound)
      check final.complete
      check namesOf(final) == toHashSet(["next/action"])
      host.finish()

suite "an insert that read the generation before a recycle":
  # `reset` checks the producer registry and does not wait for inserts in
  # flight, and a forked child that emits through the handle it INHERITED is
  # in no registry. Each case holds such an emit at one point of its insert
  # while the consumer takes the action's (incomplete or complete) union,
  # recycles the chain and lets the next action insert; then it releases the
  # emit. Whatever the emit does then, the next action's union must hold
  # exactly the next action's elements.
  const staleCases = [
    "an emit admitted before a recycle and paused before its reserve writes nothing",
    "an emit that reserved before a recycle writes only bytes the next action does not use",
    "an emit that read the generation before a recycle is refused when it is counted after it"]
  when not defined(posix):
    for name in staleCases:
      notApplicableHere(name,
        "the producer is a forked child emitting through the handle it " &
        "INHERITED, so the registry has no entry for it; a spawned Windows " &
        "child must attach, which registers it, and then `reset` refuses.")
  else:
    proc staleChild(dir, point, element: string; kid: var Child): bool =
      ## Fork the stale emitter and wait until it is paused at `point`; then
      ## detach the parent's copy, so no registry entry is left for it.
      let paused = dir / "child-paused"
      kid = startChild("inheritedStaleEmit", paused, dir / "child-release",
        point, element)
      result = waitForFile(paused)
      gInherited.detach()

    test staleCases[0]:
      # Admitted and counted under generation G, paused before its arena
      # reserve. G's union is incomplete (the count shows it). After the
      # recycle the next action inserts `x/dep`; the emit then resumes, finds
      # the bump pointer carries G+1, and writes nothing. Before, its reserve
      # rebased the pointer back to G and its record overwrote `x/dep`'s: the
      # next union came back complete holding `late/dep`.
      let dir = freshDir("stale-reserve")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = lateCap)
      check host.available
      gInherited = attachProducer(host.path0)
      check gInherited.available
      check gInherited.emit(bytesOf("first/dep")) == emInserted
      var kid: Child
      check staleChild(dir, "beforeReserve", late, kid)
      check host.attachedProducers == 0
      let first = host.collectFinal(drainBound)
      check not first.complete             # the in-flight count shows the child
      check host.reset("next") == rsReset
      var pr = attachProducer(host.path0)
      check pr.emit(bytesOf("x/dep")) == emInserted
      pr.detach()
      writeFile(dir / "child-release", "")
      check waitChild(kid) == 10 + ord(emConsumerGone)
      let final = host.collectFinal(initDuration(seconds = 10))
      check final.complete
      check namesOf(final) == toHashSet(["x/dep"])
      host.finish()

    test staleCases[1]:
      # The emit has reserved its record's bytes under G and not written
      # them. The next action's records are the same size, so a G+1 arena
      # rebased to its start would put its second record exactly on the
      # emit's bytes, and the emit's late write would replace it. The rebase
      # is held while the emit may still write: G+1's records go above it.
      let dir = freshDir("stale-write")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = lateCap)
      check host.available
      gInherited = attachProducer(host.path0)
      check gInherited.available
      check gInherited.emit(bytesOf("gen1/aa")) == emInserted
      var kid: Child
      check staleChild(dir, "afterReserve", "late/aa", kid)
      let first = host.collectFinal(drainBound)
      check not first.complete
      check host.reset("next") == rsReset
      var pr = attachProducer(host.path0)
      check pr.emit(bytesOf("gen2/aa")) == emInserted
      check pr.emit(bytesOf("gen2/bb")) == emInserted
      pr.detach()
      writeFile(dir / "child-release", "")
      # The emit may publish its claim under G (it reads as empty under G+1)
      # or meet a G+1 slot and stop; either way it is not in G+1's union.
      check waitChild(kid) in [0, 10 + ord(emConsumerGone)]
      let final = host.collectFinal(initDuration(seconds = 10))
      check final.complete
      check namesOf(final) == toHashSet(["gen2/aa", "gen2/bb"])
      host.finish()

    test staleCases[2]:
      # The emit read generation G and found the consumer alive, then paused
      # before it was counted. G's union, taken in the pause, is complete:
      # nothing was in flight. After the recycle the token is re-armed with
      # G+1, so the emit's check after its raise finds a token that is not
      # its generation's and refuses it. Before, the token was 1 under every
      # generation, the emit was admitted and published under G after G's
      # union had been taken, and it returned emInserted for an element in no
      # union.
      let dir = freshDir("stale-admit")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = lateCap)
      check host.available
      gInherited = attachProducer(host.path0)
      check gInherited.available
      check gInherited.emit(bytesOf("first/dep")) == emInserted
      var kid: Child
      check staleChild(dir, "beforeRaise", late, kid)
      let first = host.collectFinal(drainBound)
      check first.complete
      check namesOf(first) == toHashSet(["first/dep"])
      check host.reset("next") == rsReset
      writeFile(dir / "child-release", "")
      check waitChild(kid) == 10 + ord(emConsumerGone)
      let final = host.collectFinal(initDuration(seconds = 10))
      check final.complete
      check final.elements.len == 0
      host.finish()

reportNotApplicable()
