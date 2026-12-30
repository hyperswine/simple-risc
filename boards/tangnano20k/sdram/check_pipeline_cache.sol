# Intent: exercise the three-stage cache port and undefined BSRAM collisions.
#
# The fixture compares reads and every ordered masked write with an independent RAM model.
# Simulation-only source copies return X for same-address tag RAM and data RAM read/write
# collisions, as physical BSRAM is allowed to do. The production guards (the tag collision
# flag, and forwarding the whole word an updating store wrote) must keep all replies
# correct; removing either must fail. So this catches a cache that answers from an
# undefined tag or word, selects the wrong bank on a write, misses the last refill beat, or
# has lost one of the refill assertions. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_pipeline_cache.sol [--out DIRECTORY]
#
# The usual directory is output/tangnano20k/pipeline-cache-regression. Each case leaves
# its RTL copy, testbench, simulator and log there, and results.json grows as cases pass.
C = use "checks".

here = "boards/tangnano20k/sdram".

# A case: name, RTL, testbench, the exit status it must give, the text a failing run must
# print, whether every bank is swept, the line bits, the ways, and a further text a passing
# run must print ("" for none).
Case = Type (Case String String String Int String Bool Int Int String).

collision = "undefined tag collision used as a hit".
passing name rtl tb = Case name rtl tb 0 collision False 12 1 "".
banked name rtl tb bits ways = Case name rtl tb 0 collision True bits ways "".

report complete extra cases = C.object 0 (List.concat [[("complete", C.truth complete)], extra, [("cases", C.array 1 cases)]]) + "\n".

# Run one case and answer the cases passed so far with this one added.
check out passed (Case name rtl tb expected failure banks bits ways also) =
  rtlPath = "{out}/{name}.v";
  tbPath = "{out}/{name}-tb.v";
  executable = "{out}/{name}-sim";
  _ = writeNow rtlPath rtl;
  _ = writeNow tbPath tb;
  (built, compilerOut, compilerErr) = C.run (List.concat [["iverilog"],
    if banks then ["-P", "pipeline_cache_tb.LINE_BITS={bits}", "-P", "pipeline_cache_tb.BANK_SWEEP=1"] else [],
    ["-P", "pipeline_cache_tb.WAYS={ways}", "-g2012", "-s", "pipeline_cache_tb", "-o", executable, rtlPath, tbPath]]) 60000;
  _ = C.need (built == 0) "{compilerOut}{compilerErr}";
  (status, printed, complained) = C.run ["vvp", executable] 120000;
  said = "{printed}{complained}";
  _ = writeNow "{out}/{name}.log" said;
  _ = C.need (status == expected) "{name}: exit {status}\n{said}";
  bankCount = 2 ^ (bits - 7);
  wanted = if expected != 0 then failure
           else if banks then "PASS: {241 + 8 * bankCount} reads, {137 + 2 * bankCount} ordered masked writes"
           else "PASS: 241 reads, 137 ordered masked writes";
  _ = C.need (String.contains wanted said) said;
  _ = C.need (also == "" or String.contains also said) said;
  cases = List.concat [passed, [C.object 2 [("name", C.text name), ("passed", C.truth True),
    ("expected_exit", C.number expected), ("rtl_sha256", C.text (C.digest rtl)),
    ("testbench_sha256", C.text (C.digest tb)), ("output", C.text said)]]];
  _ = writeNow "{out}/results.json" (report False [] cases);
  _ = print "{name}: PASS";
  cases.

>! out = C.outDir (args Unit) "output/tangnano20k/pipeline-cache-regression";
   _ = C.folder out;
   source = readPath "{here}/pipeline_cache.v";
   fixture = readPath "{here}/pipeline_cache_tb.v";
   # Write-update is the default; the original invalidating policy keeps its own run.
   defaultPolicy = "parameter WRITE_UPDATE=1,";
   _ = C.only defaultPolicy source "review the default write policy";
   updating = source;
   invalidating = String.replace defaultPolicy "parameter WRITE_UPDATE=0," source;
   twoWayUpdating = String.replace "parameter WAYS=1," "parameter WAYS=2," updating;
   twoWayInvalidating = String.replace "parameter WAYS=1," "parameter WAYS=2," invalidating;
   bankGuard = "(words_index>>9)==b";
   _ = C.only bankGuard source "review the bank write select";
   way1BankGuard = "b1==(words_index>>9)";
   _ = C.only way1BankGuard source "review the way 1 bank write select";
   read = "if(advance)entry_tag<=tags[cpu_address[LINE_BITS+1:2]];";
   _ = C.only read source "update the collision injection for the current tag read port";
   # Every invalidating store writes a tag: the most tag collisions.
   poisoned = String.replace read "if(advance)entry_tag<=(tag_write && tag_write_index==cpu_address[LINE_BITS+1:2]) ? \{(20-LINE_BITS)\{1'bx}}:tags[cpu_address[LINE_BITS+1:2]];" invalidating;
   declaration = "integer delay=0,";
   finish = "$display(\"PASS: %0d reads,";
   _ = C.only declaration fixture "review the testbench declarations";
   _ = C.only finish fixture "review the testbench's final PASS line";
   checked = String.replace finish "if(collisions==0)$fatal(1,\"tag collision poisoning was not exercised\");
       $display(\"PASS: %0d logical tag collisions ignored\",collisions);
       $display(\"PASS: %0d reads," (String.replace declaration "integer collisions=0;
 always @(posedge clk)if(!reset && cache.tag_conflict && !cache.a1[21])begin
   if(cache.advance)collisions=collisions+1;
   if(!cache.filled && cache.hit1!==1'b0)$fatal(1,\"undefined tag collision used as a hit\");
 end
 integer delay=0," fixture);
   guard = "!tag_conflict && ";
   _ = C.only guard poisoned "review the tag collision guard";
   # A store that hits writes its word on the same edge as the next lookup.
   wordRead = "read_word<=mem[cpu_address[8:0]];";
   _ = C.only wordRead updating "update the collision injection for the current data read port";
   wordPoisoned = String.replace wordRead "read_word<=(words_write && words_index==cpu_address[LINE_BITS+1:0]) ? 32'bx:mem[cpu_address[8:0]];" updating;
   wordChecked = String.replace finish "if(word_collisions==0)$fatal(1,\"data collision poisoning was not exercised\");
       $display(\"PASS: %0d data read/write collisions forwarded\",word_collisions);
       $display(\"PASS: %0d reads," (String.replace declaration "integer word_collisions=0;
 always @(posedge clk)if(!reset && cache.advance && cache.words_write && cache.update &&
   cache.words_index==cache.cpu_address[7+1:0] && !cache.cpu_address[21])word_collisions=word_collisions+1;
 integer delay=0," fixture);
   wordGuard = "last_update ? last_word:merged(forwarded,last_data,last_mask)";
   _ = C.only wordGuard wordPoisoned "review the forwarded word select";
   # The fixture's backend sometimes completes with the final beat, as the clock bridge
   # does: the reply must then take that beat directly.
   capture = "cpu_word<=(memory_word_valid && memory_word_index==a2[1:0]) ? memory_rdata:fill_target;";
   _ = C.only capture source "review the final beat capture";
   # Assertion negative controls mirror the Maude refill/queue guards and prove that the
   # four-beat protocol checks are exercised, not vacuous.
   drainGuard = "wire fill_conflict=|same_line;";
   _ = C.only drainGuard invalidating "review the same-line drain guard";
   lastBeatDone = "if(phase==4 && tick%2==0)begin done<=1;phase<=0;end";
   _ = C.only lastBeatDone fixture "review the fixture's last refill beat";
   advanceBeat = "mrdata<=ram[saved_address+phase-1];beat<=phase-1;valid<=1;phase<=phase+1;";
   _ = C.only advanceBeat fixture "review the fixture's refill beat";
   cases = List.fold (check out) [] [
     passing "normal-write-update" updating fixture,
     passing "normal-invalidate" invalidating fixture,
     Case "two-way-write-update" twoWayUpdating fixture 0 collision False 12 2 "23 line fills",
     Case "two-way-invalidate" twoWayInvalidating fixture 0 collision False 12 2 "",
     banked "all-32-banks-write-update" updating fixture 12 1,
     banked "all-32-banks-invalidate" invalidating fixture 12 1,
     banked "all-16-banks-two-way-write-update" twoWayUpdating fixture 11 2,
     banked "all-16-banks-two-way-invalidate" twoWayInvalidating fixture 11 2,
     Case "missing-bank-write-select" (String.replace bankGuard "1'b1" source) fixture 1 "reply" True 12 1 "",
     Case "missing-way1-bank-write-select" (String.replace way1BankGuard "1'b1" twoWayUpdating) fixture 1 "reply" True 11 2 "",
     passing "tag-collision-poison" poisoned checked,
     Case "missing-collision-guard" (String.replace guard "" poisoned) checked 1 collision False 12 1 "",
     passing "data-collision-poison" wordPoisoned wordChecked,
     Case "missing-data-forward" (String.replace wordGuard "merged(forwarded,last_data,last_mask)" wordPoisoned) wordChecked 1 "reply" False 12 1 "",
     Case "missing-final-beat-capture" (String.replace capture "cpu_word<=fill_target;" source) fixture 1 "reply" False 12 1 "",
     Case "assert-missing-same-line-drain" (String.replace drainGuard "wire fill_conflict=1'b0;" invalidating) fixture 1 "ASSERT: refill overlaps a queued store to its line" False 12 1 "",
     Case "assert-incomplete-refill" updating (String.replace lastBeatDone "if(phase==3 && tick%2==0)begin done<=1;phase<=0;end" fixture) 1 "ASSERT: refill completed before all four beats" False 12 1 "",
     Case "assert-duplicate-refill-beat" updating (String.replace advanceBeat "mrdata<=ram[saved_address+phase-1];beat<=phase-1;valid<=1;phase<=phase==2 ? phase:phase+1;" fixture) 1 "ASSERT: duplicate refill beat" False 12 1 ""];
   writeNow "{out}/results.json" (report True [("source_sha256", C.text (C.digest source)), ("fixture_sha256", C.text (C.digest fixture))] cases).
