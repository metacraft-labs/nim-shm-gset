## STRICT EXPECTED FAILURE: a case that demonstrates a defect which is known
## and not yet fixed, kept in the suite without turning it red, and without
## letting a fix (or an accidental one) go unnoticed.
##
## `std/unittest` has no expected-failure marker, and the two obvious
## substitutes are both wrong. A skipped case asserts nothing in either
## direction. A case whose assertion is inverted (`check not fixed`) asserts the
## DEFECT, so the fix turns it red for the wrong reason and a reader takes the
## defect for the specification. This module keeps the assertion as the fix
## must satisfy it and changes only how its outcome is reported:
##
##   * `checkFixed cond` is the claim the defect breaks, written the way the fix
##     must make it hold. While `cond` is false it prints
##     `[DEFECT STILL PRESENT] <file>(<line>): <cond>` and the case goes on.
##   * Every ordinary `check` in the case is the FIXTURE: the setup really did
##     what the scenario needs (the chain was reused, the producer was admitted,
##     the pid was reused). A failing `check` fails the case as usual, so a
##     broken fixture is never mistaken for the defect.
##   * The case passes, reported as `[OK] EXPECTED FAILURE: <name>`, only when
##     every `check` held AND at least one `checkFixed` did not.
##   * When every `checkFixed` holds, the case FAILS with `UNEXPECTED PASS`.
##     That is the signal that the defect is gone: make the case must-pass by
##     renaming `expectedFailure` to `test` and each `checkFixed` to `check`,
##     with no assertion weakened, and close the record that describes it.
##
## A module that uses this calls `reportExpectedFailures()` once at its end, so
## the roll-up of defects still present is printed after the unittest output and
## cannot be read as part of the [OK] count.

import std/unittest

var gDefectsSeen: seq[string]
var gInExpectedFailure: bool
var gExpectedFailures: seq[string]

template checkFixed*(cond: untyped) =
  ## The assertion the fix must satisfy. Only valid inside `expectedFailure`.
  bind gDefectsSeen, gInExpectedFailure
  doAssert gInExpectedFailure, "checkFixed used outside expectedFailure"
  if not (cond):
    let ii = instantiationInfo(fullPaths = false)
    let msg = ii.filename & "(" & $ii.line & "): " & astToStr(cond)
    echo "    [DEFECT STILL PRESENT] ", msg
    gDefectsSeen.add msg

template expectedFailure*(name: string; body: untyped) =
  ## A `test` that demonstrates a defect that is not fixed yet. See the module
  ## header for what passes, what fails and what to do on an unexpected pass.
  bind gDefectsSeen, gInExpectedFailure, gExpectedFailures
  test "EXPECTED FAILURE: " & name:
    gDefectsSeen.setLen(0)
    gInExpectedFailure = true
    try:
      body
    finally:
      gInExpectedFailure = false
    if testStatusIMPL == TestStatus.OK:
      if gDefectsSeen.len > 0:
        gExpectedFailures.add name
      else:
        checkpoint("UNEXPECTED PASS: every checkFixed assertion holds, so " &
          "the defect this case demonstrates looks fixed. Make the case " &
          "must-pass (rename expectedFailure to test and each checkFixed " &
          "to check) and close the record that describes the defect.")
        fail()

proc reportExpectedFailures*() =
  ## Print the roll-up of the defects this module demonstrated. Call once, at
  ## the end of a test module that uses `expectedFailure`.
  if gExpectedFailures.len > 0:
    echo ""
    echo "[EXPECTED-FAILURE] ", gExpectedFailures.len,
      " known defect(s) are still present; each case asserts the fixed ",
      "behaviour and turns red when that behaviour arrives:"
    for n in gExpectedFailures: echo "    - ", n
