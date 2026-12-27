## A chain byte budget bounds the total size of a set's shard files.
##
## WHY. Without one, only the per-shard cap (`MaxShardBytes`) and growth
## geometry bounded a chain: roughly 1.4 GiB at io-mon's default sizes, a figure
## nobody chose. A monitored action whose capture grows without end can then
## fill the disk or tmpfs under the whole host. io-mon gives each capture a byte
## budget, and on the shared-memory transport that budget has to be enforced
## where the chain grows, which is in whichever process finds the newest shard
## full. So the budget lives in shard0's header, set by the owner, and every
## producer that attaches obeys it.
##
## WHAT IS PINNED.
## * With a budget, growth that would take the chain's total shard bytes past
##   it is refused, as a SIGNALLED saturation (`isSaturated`,
##   `growthFailures() > 0`), and the shard files on disk stay within it.
## * A second handle attached by `path0` (a producer) reads the same budget and
##   is refused the same way.
## * A budget of 0 is no budget: the chain grows as before.
##
## No mocks: real shard files in a temporary directory.

import std/[os, strutils, unittest]
import shm_gset

proc freshDir(tag: string): string =
  result = getTempDir() / ("shm-gset-budget-" & tag & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(c)

proc shardBytesOnDisk(dir: string): int64 =
  for kind, p in walkDir(dir):
    if kind == pcFile and ".shard" in p.extractFilename and
        ".shardtmp." notin p.extractFilename:
      result += getFileSize(p)

suite "shm-gset chain byte budget":

  test "growth past the budget is a signalled saturation, and the chain stays within it":
    let dir = freshDir("bounded")
    defer: removeDir(dir)
    const Budget = 64'u64 * 1024
    var s = createSet(dir, "io-mon", "edge", shard0Cap = 64,
                      shard0ArenaCap = 2048, chainBudgetBytes = Budget)
    require s.available
    check s.chainBudgetBytes() == Budget
    var saturated = 0
    for i in 0 ..< 20_000:
      if s.insert(bytesOf("path/to/file-" & $i & ".h")) == isSaturated:
        inc saturated
    checkpoint("shards=" & $s.shardCount() & " on disk=" & $shardBytesOnDisk(dir) &
      " saturated inserts=" & $saturated)
    check saturated > 0
    check s.growthFailures() > 0
    check uint64(shardBytesOnDisk(dir)) <= Budget
    s.detach()

  test "a producer attached by path0 obeys the owner's budget":
    let dir = freshDir("producer")
    defer: removeDir(dir)
    const Budget = 64'u64 * 1024
    var owner = createSet(dir, "io-mon", "edge", shard0Cap = 64,
                          shard0ArenaCap = 2048, chainBudgetBytes = Budget)
    require owner.available
    var producer = attachSet(owner.path0)
    require producer.available
    check producer.chainBudgetBytes() == Budget
    var saturated = 0
    for i in 0 ..< 20_000:
      if producer.insert(bytesOf("p/" & $i)) == isSaturated:
        inc saturated
    check saturated > 0
    check owner.growthFailures() > 0
    check uint64(shardBytesOnDisk(dir)) <= Budget
    producer.detach()
    owner.detach()

  test "a budget of 0 is no budget":
    let dir = freshDir("unbounded")
    defer: removeDir(dir)
    var s = createSet(dir, "io-mon", "edge", shard0Cap = 64, shard0ArenaCap = 2048)
    require s.available
    check s.chainBudgetBytes() == 0
    for i in 0 ..< 20_000:
      check s.insert(bytesOf("path/to/file-" & $i & ".h")) in {isInserted, isExists}
    check s.growthFailures() == 0
    check uint64(shardBytesOnDisk(dir)) > 64'u64 * 1024
    s.detach()
