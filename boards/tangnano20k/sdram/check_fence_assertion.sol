# Intent: unit-test the CPU FENCE.I monitor and its stale-buffer negative controls. It
# catches a monitor that no longer fires when FENCE.I consumes an instruction buffered
# before the fence, or when pre-fence pipeline state survives the flush: both controls must
# stop with their assertion, and the memory-refetch case must pass. Run from the repository
# root:
#
#   sol boards/tangnano20k/sdram/check_fence_assertion.sol [--out DIRECTORY]
#
# --out isolates the artifacts for concurrent experiment callers; the usual directory is
# output/tangnano20k/fence-assertion. Each case leaves <name>.log, and results.json lists
# them all.
C = use "checks".

here = "boards/tangnano20k/sdram".

# Each case: its name, the stale source it injects, the exit status and the line it must give.
cases = [
  ("memory-refetch", 0, 0, "PASS: FENCE.I commit requires a memory fetch"),
  ("stale-prefetch", 1, 1, "ASSERT: FENCE.I consumed pre-fence buffered instruction before memory refetch"),
  ("surviving-buffer", 2, 1, "ASSERT: FENCE.I pre-fence pipeline state survived flush")].

check out (name, stale, expected, required) =
  executable = "{out}/{name}-sim";
  (built, compilerOut, compilerErr) = C.run ["iverilog", "-g2012", "-s", "pipeline_fence_assertions_tb",
    "-P", "pipeline_fence_assertions_tb.STALE_SOURCE={stale}", "-o", executable,
    "{here}/pipeline_fence_assertions.v", "{here}/pipeline_fence_assertions_tb.v"] 60000;
  _ = C.need (built == 0) "{compilerOut}{compilerErr}";
  (status, printed, complained) = C.run ["vvp", executable] 60000;
  said = "{printed}{complained}";
  _ = writeNow "{out}/{name}.log" said;
  _ = C.need (status == expected) "{name}: exit {status}\n{said}";
  _ = C.need (String.contains required said) "{name}: missing expected result\n{said}";
  _ = print "{name}: PASS";
  C.object 2 [("name", C.text name), ("passed", C.truth True), ("expected_exit", C.number expected)].

>! out = C.outDir (args Unit) "output/tangnano20k/fence-assertion";
   _ = C.folder out;
   results = List.map (check out) cases;
   writeNow "{out}/results.json" (C.object 0 [("complete", C.truth True), ("cases", C.array 1 results)] + "\n").
