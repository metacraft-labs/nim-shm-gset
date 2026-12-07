## A pool does not keep a grown chain warm.
##
## WHY. `release` kept every released chain idle, with every shard it had
## grown, up to `maxIdle` chains (default 8): reset clears a chain's contents
## but keeps its shards. A pool that served even one runaway action then held
## that action's whole grown chain resident for as long as the process lived.
## Measured against io-mon's defaults, that is up to about 8 x 1.4 GiB idle.
## The operator decided (2026-12-07) that a grown chain is retired on release
## instead of kept warm; what the pool amortises is creating shard0, and a
## chain that never grew is still recycled.
##
## WHAT IS PINNED.
## * A chain released with more shards than `maxIdleShards` (default 1, i.e.
##   it grew at all) is retired, counted as `rrGrown`, and its files are gone.
## * A chain that did not grow is kept idle and recycled by the next acquire.
## * The pool's chains carry its `chainBudgetBytes`.
##
## No mocks: a real pool over real shard files in a temporary directory.

import std/[os, strutils, unittest]
import shm_gset
import shm_gset/pool

proc freshDir(tag: string): string =
  result = getTempDir() / ("shm-gset-retention-" & tag & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(c)

proc shardFiles(dir: string): int =
  for kind, p in walkDir(dir):
    if kind == pcFile and ".shard" in p.extractFilename and
        ".shardtmp." notin p.extractFilename:
      inc result

suite "shm-gset pool retention":

  test "a grown chain is retired on release; an ungrown one is recycled":
    let dir = freshDir("grown")
    defer: removeDir(dir)
    var p = newSetPool(dir, shard0Cap = 64, shard0ArenaCap = 2048)
    defer: destroySetPool(p)

    var big = p.acquire("run-big")
    require big.available
    var producer = attachSet(big.path0)
    require producer.available
    for i in 0 ..< 2000:
      discard producer.insert(bytesOf("path/to/file-" & $i & ".h"))
    producer.detach()
    check shardFiles(dir) > 1          # it grew
    big.release()
    let afterBig = p.stats
    check afterBig.retired[rrGrown] == 1
    check shardFiles(dir) == 0         # retired: its files are gone

    var small = p.acquire("run-small")
    require small.available
    var producer2 = attachSet(small.path0)
    require producer2.available
    for i in 0 ..< 5:
      discard producer2.insert(bytesOf("small-" & $i))
    producer2.detach()
    small.release()
    check p.stats.retired[rrGrown] == 1   # not retired
    var again = p.acquire("run-again")
    require again.available
    check p.stats.recycledAcquires == 1   # the ungrown chain was recycled
    again.release()

  test "the pool's chains carry its chain budget":
    let dir = freshDir("budget")
    defer: removeDir(dir)
    var p = newSetPool(dir, shard0Cap = 64, shard0ArenaCap = 2048,
                       chainBudgetBytes = 64'u64 * 1024)
    defer: destroySetPool(p)
    var l = p.acquire("run")
    require l.available
    var producer = attachSet(l.path0)
    require producer.available
    check producer.chainBudgetBytes() == 64'u64 * 1024
    producer.detach()
    l.release()
