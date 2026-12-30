# Intent: compare RAM-backed replacement decisions with the former register-vector policy.
# It catches a two-way cache whose most-recently-used RAM picks a different victim than a
# vector of registers would, and a read of that RAM that leaks the undefined value physical
# block RAM may give when the same entry is written on the same edge: with the read-through
# select removed the run must be refused. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_cache_mru.sol [--out DIRECTORY]
#
# The usual directory is output/tangnano20k/cache-mru-regression. Each case leaves its RTL
# copy, testbench, simulator and log there, and results.json grows as cases pass.
C = use "checks".

here = "boards/tangnano20k/sdram".

monitor = "
 reg [(1<<LINE_BITS)-1:0] reference_mru;
 integer mru_checks=0,mru_collisions=0;
 always @(posedge clk)begin
   if(reset)reference_mru<=0;
   else begin
     if(cache.advance && cache.v1 && !cache.a1[21] && !cache.same_fill_set &&
        cache.entry_tag[19-LINE_BITS] && cache.entry_tag_way1[19-LINE_BITS])begin
       mru_checks=mru_checks+1;
       if(cache.victim_way1 !== ~reference_mru[cache.a1[LINE_BITS+1:2]])
         $fatal(1,\"MRU replacement differs from register-vector reference\");
     end
     if(cache.advance && cache.mru_write && !cache.clearing &&
        cache.mru_index==cache.cpu_address[LINE_BITS+1:2])mru_collisions=mru_collisions+1;
     if(cache.advance && cache.v2 && cache.hit2 && !cache.a2[21])
       reference_mru[cache.a2[LINE_BITS+1:2]]<=cache.way2;
     if(cache.tag_fill)reference_mru[cache.a2[LINE_BITS+1:2]]<=cache.way2;
   end
 end
".

trace = "
   // Three tags in one set: hits change MRU before the third tag evicts.
   // Repeated same-line hits also force lookup/write collisions.
   for(i=0;i<8;i=i+1)begin
     add(384,0,0,15);add(384+(1<<(LINE_BITS+2)),0,0,15);
     add(384,0,0,15);add(384,0,0,15);add(384,0,0,15);
     add(384+(2<<(LINE_BITS+2)),0,0,15);
     add(384+(1<<(LINE_BITS+2)),0,0,15);
   end
".

# The testbench with the reference monitor, the eviction trace and the coverage lines.
instrumented fixture =
  watched = String.replace " integer delay=0," "{monitor}\n integer delay=0," fixture;
  traced = String.replace "   repeat(4)@(negedge clk);reset=0;" "{trace}\n   repeat(4)@(negedge clk);reset=0;" watched;
  String.replace "       $display(\"PASS: %0d reads," "
       if(mru_checks==0 || mru_collisions==0)$fatal(1,\"MRU coverage missing\");
       $display(\"PASS: %0d MRU decisions, %0d lookup/write collisions\",mru_checks,mru_collisions);
       $display(\"PASS: %0d reads," traced.

report complete sourceDigest cases = C.object 0 [
  ("complete", C.truth complete), ("source_sha256", C.text sourceDigest), ("cases", C.array 1 cases)] + "\n".

# One case: an RTL copy with its write policy, the line bits, and whether the run must be
# refused. It answers the cases passed so far with this one added.
check out fixture sourceDigest passed (name, rtl, bits, policy, refusal) =
  rtlPath = "{out}/{name}.v";
  tbPath = "{out}/{name}-tb.v";
  binary = "{out}/{name}-sim";
  _ = writeNow rtlPath (String.replace "parameter WRITE_UPDATE=1," "parameter WRITE_UPDATE={policy}," rtl);
  _ = writeNow tbPath fixture;
  _ = C.must ["iverilog", "-g2012", "-s", "pipeline_cache_tb", "-Ppipeline_cache_tb.WAYS=2",
    "-Ppipeline_cache_tb.LINE_BITS={bits}", "-o", binary, rtlPath, tbPath] 60000;
  (status, printed, complained) = C.run ["vvp", binary] 120000;
  output = "{printed}{complained}";
  _ = writeNow "{out}/{name}.log" output;
  _ = if refusal then C.need (status != 0 and String.contains "MRU replacement differs from register-vector reference" output) output
      else C.need (status == 0 and String.contains "lookup/write collisions" output and String.contains "ordered masked writes" output) output;
  cases = List.concat [passed, [C.object 2 [("name", C.text name), ("passed", C.truth True),
    ("expected_refusal", C.truth refusal), ("output", C.text output)]]];
  _ = writeNow "{out}/results.json" (report False sourceDigest cases);
  _ = print "{name}: PASS";
  cases.

>! out = C.outDir (args Unit) "output/tangnano20k/cache-mru-regression";
   _ = C.folder out;
   source = readPath "{here}/pipeline_cache.v";
   fixture = instrumented (readPath "{here}/pipeline_cache_tb.v");
   select = "entry_mru=entry_mru_bypass ? entry_mru_write:entry_mru_raw";
   _ = C.only select source "review the current MRU read-through select";
   read = "entry_mru_raw<=mru[cpu_address[LINE_BITS+1:2]];";
   _ = C.only read source "review the current MRU read";
   # Poison only the RAM output on collisions. The registered read-through must make the
   # underlying memory's read-during-write result unobservable.
   poisoned = String.replace read "entry_mru_raw<=((mru_write && mru_index==cpu_address[LINE_BITS+1:2]) ? 1'bx:mru[cpu_address[LINE_BITS+1:2]]);" source;
   missing = String.replace select "entry_mru=entry_mru_raw" source;
   sourceDigest = C.digest source;
   _ = writeNow "{out}/results.json" (report False sourceDigest []);
   cases = List.fold (check out fixture sourceDigest) [] [
     ("small-update", source, 7, 1, False),
     ("full-update", source, 11, 1, False),
     ("full-invalidate", source, 11, 0, False),
     ("poisoned-read", poisoned, 11, 1, False),
     ("missing-bypass", missing, 11, 1, True)];
   writeNow "{out}/results.json" (report True sourceDigest cases).
