## Common producer/consumer interface (README "The transport interface") — SET
## implementation.
##
## Asserts the transport-agnostic surface: the host lifecycle (create → path0 →
## snapshot/merge → detach), the producer `emit` status mapping
## ({inserted|exists|consumerGone|oversize|saturated|unavailable}), that the hot
## path is serialization-free (opaque byte blobs), and that a multi-process
## fork/probe-storm through `emit` yields the exact union (LF-1). The
## async-signal-safe `emitNoGrow` is graded too: it publishes into shard0, never
## grows the chain, bumps the growth-failure counter when shard0 cannot take
## the element, and works from inside a real signal handler. Every check
## asserts.

import std/[monotimes, os, sets, strutils, times, unittest]
import shm_gset/transport
from shm_gset import SchedulePoint, setScheduleHook
import ./xproc
when defined(posix):
  import std/posix

when not defined(shmGSetScheduleHooks):
  {.error: "build this file with -d:shmGSetScheduleHooks: the final-union " &
    "cases pause an admitted emit through the schedule hooks".}

var tmpCtr = 0
proc freshDir(tag: string): string = freshTestDir("shmgset-xport", tag, tmpCtr)

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(c)

proc strOf(b: seq[byte]): string =
  result = newString(b.len)
  for i in 0 ..< b.len: result[i] = char(b[i])

# --- child roles (see tests/xproc.nim) --------------------------------------

proc stormProducer(args: seq[string]) =
  ## One producer of the LF-1 probe storm: attach to `path0`, emit `perProc`
  ## distinct elements `dupFactor` times each, detach. Everything it needs is in
  ## `args`, so the same body is a forked child on POSIX and a spawned one on
  ## Windows.
  let
    path0 = args[0]
    c = parseInt(args[1])
    perProc = parseInt(args[2])
    dupFactor = parseInt(args[3])
  var pr = attachProducer(path0)
  if not pr.available: exitChild(2)
  for j in 0 ..< perProc:
    let e = bytesOf("c" & $c & "/dep-" & $j)
    for _ in 0 ..< dupFactor:
      case pr.emit(e)
      of emInserted, emExists: discard
      else: (pr.detach(); exitChild(3))
  pr.detach()
  exitChild(0)

registerChildRole("stormProducer", stormProducer)

# A producer handle the CHILD inherits across `fork` and never re-attaches, so
# the chain's registry has no entry for the child (see the final-union suite).
var gInherited: SetProducer
var gPausedFile: string
var gReleaseWaitFile: string
var gChildPaused: bool

proc pauseUntilReleased(p: SchedulePoint) {.gcsafe, raises: [].} =
  ## Once, at the slot claim: say so, then wait (up to 10 s) for the release.
  if p == spBeforeSlotCas and not gChildPaused:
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
  ## POSIX fork only: emit `args[2]` through the INHERITED handle, paused before
  ## its slot claim until `args[1]` appears; 0 when it returned emInserted.
  gPausedFile = args[0]
  gReleaseWaitFile = args[1]
  setScheduleHook(pauseUntilReleased)
  let st = gInherited.emit(bytesOf(args[2]))
  setScheduleHook(nil)
  exitChild(if st == emInserted: 0 else: 10 + ord(st))

registerChildRole("inheritedInFlightEmit", inheritedInFlightEmit)
xprocChildEntry()

suite "transport interface (common producer/consumer surface)":
  test "host lifecycle + producer emit status mapping":
    let dir = freshDir("emit")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
    check host.available
    check host.path0.endsWith(".shard0")

    var prod = attachProducer(host.path0)
    check prod.available
    check prod.emit(bytesOf("alpha")) == emInserted
    check prod.emit(bytesOf("beta")) == emInserted
    check prod.emit(bytesOf("alpha")) == emExists      # idempotent
    check prod.emit(bytesOf("alpha")) == emExists
    check prod.emit(newSeq[byte](0)) == emInserted     # empty element allowed

    # Host reads the merged distinct set (source of truth).
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got.len == 3
    check "alpha" in got and "beta" in got and "" in got
    check host.growthFailures() == 0

    # Once the host finishes (marks consumer gone), a late producer emit
    # fast-fails with emConsumerGone (LF-4) instead of writing to an orphan.
    prod.detach()
    var late = attachProducer(host.path0)
    check late.available
    host.finish()
    check late.emit(bytesOf("gamma")) == emConsumerGone
    late.detach()

  test "unavailable producer (LF-2 fail-fast) reports emUnavailable":
    let dir = freshDir("unavail")
    defer: removeDir(dir)
    var prod = attachProducer(dir / "does-not-exist.shard0")
    check (not prod.available)
    check prod.emit(bytesOf("x")) == emUnavailable

  test "oversize cap ⇒ emOversize (mcIncomplete path)":
    let dir = freshDir("oversize")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
    check host.available
    # A producer with a hard 8-byte frame cap refuses larger elements rather than
    # dropping them silently; io-mon turns emOversize into an mcIncomplete marker.
    var prod = attachProducer(host.path0, maxElementBytes = 8)
    check prod.available
    check prod.emit(bytesOf("tiny")) == emInserted        # 4 bytes: fits
    check prod.emit(bytesOf("this-is-way-too-long")) == emOversize
    # The oversize element is NOT in the set (refused, not torn/half-written).
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got == toHashSet(@["tiny"])
    check host.growthFailures() == 0
    host.finish()

  test "multi-process probe storm through emit == exact union (LF-1)":
    let dir = freshDir("storm")
    defer: removeDir(dir)
    const
      nProc = 4
      perProc = 700
      dupFactor = 6
    var host = startHost(dir, "edge", shard0Cap = 128, shard0ArenaCap = 4096)
    check host.available
    let path0 = host.path0

    var kids: seq[Child]
    for c in 0 ..< nProc:
      kids.add startChild("stormProducer", path0, c, perProc, dupFactor)
    for k in kids.mitems:
      check waitChild(k) == 0

    var expected = initHashSet[string]()
    for c in 0 ..< nProc:
      for j in 0 ..< perProc:
        expected.incl("c" & $c & "/dep-" & $j)
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got.len == nProc * perProc          # zero loss
    check got == expected                      # zero phantom
    check host.growthFailures() == 0
    host.finish()

# The producer the signal-handler case publishes through. A global, because a
# signal handler takes no argument; it is attached before the handler is
# installed and detached after the signal has been handled.
var signalProducer: SetProducer
var signalEmitStatus: EmitStatus

when defined(posix):
  proc c_raise(signum: cint): cint {.importc: "raise", header: "<signal.h>".}
    ## raise(3): the signal is handled before it returns (POSIX).

  proc emitFromSignalHandler(signum: cint) {.noconv.} =
    signalEmitStatus = signalProducer.emitNoGrow(
      [byte('s'), byte('i'), byte('g')])

suite "emitNoGrow: the async-signal-safe, never-growing emit":
  test "publishes into shard0 and never grows the chain":
    let dir = freshDir("nogrow")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
    check host.available
    var prod = attachProducer(host.path0)
    check prod.available
    check prod.emitNoGrow(bytesOf("loss")) == emInserted
    check prod.emitNoGrow(bytesOf("loss")) == emExists     # idempotent
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got == toHashSet(@["loss"])
    check host.shardCount() == 1
    check host.growthFailures() == 0
    prod.detach()
    host.finish()

  test "after the chain grew, a no-grow element lands in shard0 and is read":
    let dir = freshDir("nogrow-grown")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 8, shard0ArenaCap = 1024)
    check host.available
    var prod = attachProducer(host.path0)
    check prod.available
    for j in 0 ..< 200:
      check prod.emit(bytesOf("dep-" & $j)) == emInserted
    let grown = host.shardCount()
    check grown > 1
    # shard0 is full by now, so a fresh element may not fit; either outcome is
    # a sound one, and neither grows the chain.
    let st = prod.emitNoGrow(bytesOf("late"))
    check st in {emInserted, emSaturated}
    check host.shardCount() == grown
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got.len == 200 + (if st == emInserted: 1 else: 0)
    if st == emInserted:
      check "late" in got
      check host.growthFailures() == 0
    else:
      check host.growthFailures() == 1
    prod.detach()
    host.finish()

  test "a full shard0 bumps the growth-failure counter instead of growing":
    let dir = freshDir("nogrow-full")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 8, shard0ArenaCap = 4096)
    check host.available
    var prod = attachProducer(host.path0)
    check prod.available
    var inserted = 0
    var saturated = false
    for j in 0 ..< 64:
      case prod.emitNoGrow(bytesOf("e-" & $j))
      of emInserted: inc inserted
      of emSaturated:
        saturated = true
        break
      else:
        check false
    check saturated
    check inserted > 0
    check host.shardCount() == 1               # never grew
    check host.growthFailures() == 1           # signalled, never silent
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got.len == inserted                  # nothing torn or half-written
    prod.detach()
    host.finish()

  test "an element over the producer's cap is refused, not published":
    let dir = freshDir("nogrow-oversize")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
    check host.available
    var prod = attachProducer(host.path0, maxElementBytes = 8)
    check prod.available
    check prod.emitNoGrow(bytesOf("tiny")) == emInserted
    check prod.emitNoGrow(bytesOf("this-is-way-too-long")) == emOversize
    var got = initHashSet[string]()
    for e in host.items: got.incl strOf(e)
    check got == toHashSet(@["tiny"])
    check host.growthFailures() == 0          # refused, not a growth failure
    prod.detach()
    host.finish()

  test "a detached or never-attached producer is unavailable":
    let dir = freshDir("nogrow-detached")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
    check host.available
    var prod = attachProducer(host.path0)
    check prod.available
    prod.detach()
    check prod.emitNoGrow(bytesOf("x")) == emUnavailable
    var missing = attachProducer(dir / "does-not-exist.shard0")
    check missing.emitNoGrow(bytesOf("x")) == emUnavailable
    check host.growthFailures() == 0
    host.finish()

  when not defined(posix):
    notApplicableHere("publishes from inside a real signal handler",
      "the case delivers a POSIX signal to the test process and publishes " &
      "from its handler. Windows has no POSIX signals; the call itself is " &
      "covered there by the other no-grow cases, which make the same insert " &
      "outside a handler.")
  else:
    test "publishes from inside a real signal handler":
      let dir = freshDir("nogrow-signal")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = 64, shard0ArenaCap = 8192)
      check host.available
      signalProducer = attachProducer(host.path0)
      check signalProducer.available
      signalEmitStatus = emUnavailable
      var sa, old: Sigaction
      sa.sa_handler = emitFromSignalHandler
      check sigemptyset(sa.sa_mask) == 0
      sa.sa_flags = 0
      check sigaction(SIGUSR1, sa, old) == 0
      check c_raise(SIGUSR1) == 0
      check sigaction(SIGUSR1, old, nil) == 0
      check signalEmitStatus == emInserted
      var got = initHashSet[string]()
      for e in host.items: got.incl strOf(e)
      check got == toHashSet(@["sig"])
      signalProducer.detach()
      host.finish()

# --- the final union and a producer that is still attached (LF-1) -----------
#
# A walk of `items` is not the final union while a producer is still attached:
# the producer can publish into a slot the walk has already passed, its `emit`
# returns `emInserted`, and the element is in no union and in no counter. LF-1
# allows an element to be missing from the union only with an explicit loss
# marker. So the host takes the union that is evidence with `collectFinal`:
# close admission, drain (no live producer in the registry, no insert in
# flight), then walk; `complete = false` when the drain did not finish within
# its bound, and the caller grades that evidence incomplete.
#
# The race is driven deterministically through the schedule hooks (this file is
# built with `-d:shmGSetScheduleHooks`): an `emit` is paused after it was
# admitted and before it publishes, and the consumer takes the final union
# while it is paused. The producer is in-process where the property is about
# the chain (the same convention as the pool suite), and a forked child where
# it is about a producer the registry does not show.

const
  lateCap = 1024
  lateDeps = 100
  late = "late/dep"

let drainBound = initDuration(milliseconds = 200)

proc depNames(): seq[string] =
  for j in 0 ..< lateDeps: result.add "edge/dep-" & $j

proc namesOf(u: FinalUnion): HashSet[string] =
  for e in u.elements: result.incl strOf(e)

# The consumer side of the in-process race, run from inside the producer's
# paused `emit` by the thread's schedule hook.
var gFinalHost: ptr SetHost
var gFinalUnion: FinalUnion
var gFinalTaken: bool

proc finalUnionAtSlotClaim(p: SchedulePoint) {.gcsafe, raises: [].} =
  ## Once, at the paused insert's slot claim: take the final union. The emit
  ## was admitted while the consumer was alive and is counted in flight; its
  ## record is written and not yet published.
  if p == spBeforeSlotCas and not gFinalTaken:
    gFinalTaken = true
    {.cast(gcsafe).}:
      try:
        gFinalUnion = gFinalHost[].collectFinal(drainBound)
      except CatchableError:
        discard

# The parent side of the cross-process case: the drain releases the paused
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

suite "the final union and a producer that is still attached (LF-1)":
  test "an element emitted before the final read is in the union":
    # CONTROL: the same chain and elements, every one emitted and the producer
    # detached before the consumer takes the final union. The drain finishes,
    # so the union is complete and holds all of them: the case below fails for
    # the timing, not for the element or the fixture.
    let dir = freshDir("final-union-before")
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
    let dir = freshDir("final-union-during")
    defer: removeDir(dir)
    var host = startHost(dir, "edge", shard0Cap = lateCap)
    check host.available
    var pr = attachProducer(host.path0)
    check pr.available
    let deps = depNames()
    for d in deps: check pr.emit(bytesOf(d)) == emInserted
    gFinalHost = addr host
    gFinalTaken = false
    gFinalUnion = FinalUnion()
    setScheduleHook(finalUnionAtSlotClaim)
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
    # Admission stays closed: an emit that starts now is refused.
    check pr.emit(bytesOf("after/the/final/union")) == emConsumerGone
    pr.detach()
    host.finish()

  test "a producer still attached when the bound runs out leaves the union marked incomplete":
    # DRAIN TIMEOUT. Nothing is in flight, but the producer never detaches (a
    # descendant that outlives its tree), so the registry shows it alive for
    # the whole bound. The union still comes back, with every element, and it
    # says it is incomplete. Once the producer has gone the same call is
    # complete.
    let dir = freshDir("final-union-timeout")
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
    # Admission is closed on both emit paths, and the producer is still there.
    check pr.emit(bytesOf("after/the/bound")) == emConsumerGone
    check pr.emitNoGrow(bytesOf("after/the/bound/no-grow")) == emConsumerGone
    check host.attachedProducers == 1
    pr.detach()
    let again = host.collectFinal(drainBound)
    check again.complete
    check namesOf(again) == toHashSet(deps)
    host.finish()

  when not defined(posix):
    notApplicableHere("an insert in flight from a producer the registry does not show is waited for",
      "the producer is a forked child emitting through the handle it " &
      "INHERITED, so the registry has no entry for it and only the chain's " &
      "in-flight count shows its insert. A spawned Windows child shares no " &
      "handle with its parent and must attach, which registers it; the drain " &
      "then waits on the registry, which the timeout case covers.")
  else:
    test "an insert in flight from a producer the registry does not show is waited for":
      # The registry shows no live producer: the parent detached, and the
      # forked child never attached (it emits through the handle it
      # inherited). The child's emit is admitted and paused before it
      # publishes, so only the in-flight count can hold the drain. The drain
      # releases the child the first time it waits, and must then see the
      # element. A drain that read only the registry would take the union at
      # once, call it complete, and miss the element the child publishes after.
      let dir = freshDir("final-union-inflight")
      defer: removeDir(dir)
      var host = startHost(dir, "edge", shard0Cap = lateCap)
      check host.available
      gInherited = attachProducer(host.path0)
      check gInherited.available
      let deps = depNames()
      for d in deps: check gInherited.emit(bytesOf(d)) == emInserted
      let paused = dir / "child-paused"
      let release = dir / "child-release"
      var kid = startChild("inheritedInFlightEmit", paused, release, late)
      var waitedMs = 0
      while not fileExists(paused) and waitedMs < 10_000:
        sleep(1); inc waitedMs
      check fileExists(paused)              # the child is inside its emit
      gInherited.detach()
      check host.attachedProducers == 0     # nobody in the registry
      gReleaseFile = release
      gDrainPolled = false
      setScheduleHook(releaseChildOnDrainPoll)
      let final = host.collectFinal(initDuration(seconds = 10))
      setScheduleHook(nil)
      check waitChild(kid) == 0             # its emit returned emInserted
      check gDrainPolled                    # the drain had to wait for it
      check final.complete
      check late in namesOf(final)
      check namesOf(final).len == lateDeps + 1
      host.finish()

reportNotApplicable()
