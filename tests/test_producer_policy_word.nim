## A producer reads a policy-owned control word through ITS OWN mapping.
##
## WHY. A consumer may publish a value to every producer through an extra
## control word of shard0: io-mon's host writes the digest of the action's
## blessing pin there before it spawns any producer, and each producer must
## read it through the same mapping its elements go through. A second
## attachment of the same path would not do: the path is chosen by the
## producer's environment, so between that attachment and the producer's own a
## symlink could be retargeted, and the value read would not be the one of the
## set the elements land in. So `readPolicyWord` exists on the producer as it
## does on the host: an acquire read, with no write counterpart on the
## producer handle.
##
## Real host, real producer, real shard files; no mocks.
import std/[os, unittest]
import shm_gset
import shm_gset/transport
import helpers/generation_policy
import ./xproc

var tmpCtr = 0
proc freshDir(tag: string): string = freshTestDir("gset-producer-word", tag, tmpCtr)

suite "a producer reads policy control words through its own mapping":
  test "the producer sees what the host wrote, and later changes":
    let dir = freshDir("read")
    defer: removeDir(dir)
    var host = startHostT(dir, "run", TestGenerationPolicy)
    defer: host.finish()
    require host.available
    # The host's write, through a core attachment of its own shard0 (what a
    # consumer does before it spawns any producer).
    var writer = attachSetT(host.path0, TestGenerationPolicy)
    require writer.available
    check writer.controlWordBumpTo(0, 0x8000_0000_0000_1234'u64) ==
      0x8000_0000_0000_1234'u64
    var p = attachProducerT(host.path0, TestGenerationPolicy)
    require p.available
    let first = p.readPolicyWord(0)
    check first.status == pwrRead
    check first.value == 0x8000_0000_0000_1234'u64
    # The same mapping: a later change is visible (a reader that must ignore
    # it caches its first read).
    discard writer.controlWordBumpTo(0, 0x8000_0000_0000_9999'u64)
    check p.readPolicyWord(0).value == 0x8000_0000_0000_9999'u64
    writer.detach()
    p.detach()

  test "an index the policy does not declare, and a detached producer":
    let dir = freshDir("bounds")
    defer: removeDir(dir)
    var host = startHostT(dir, "run", TestGenerationPolicy)
    defer: host.finish()
    var p = attachProducerT(host.path0, TestGenerationPolicy)
    require p.available
    check p.readPolicyWord(-1).status == pwrInvalidWord
    check p.readPolicyWord(1).status == pwrInvalidWord
    check p.readPolicyWord(0) == PolicyWordRead(status: pwrRead,
      generation: 1, value: 0)
    p.detach()
    check p.readPolicyWord(0).status == pwrUnavailable
