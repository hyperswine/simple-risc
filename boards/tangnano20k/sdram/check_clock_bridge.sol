# Intent: check the mailbox CDC on its own and with the real SDRAM command/pin model. It
# catches a clock bridge that loses, repeats or reorders a request or a completion between
# the CPU clock and the memory clock, at related and deliberately unrelated frequencies.
# These are digital protocol tests: they do not model metastability or sign off SDRAM
# electrical I/O timing. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_clock_bridge.sol
#
# Simulators and their logs go to output/tangnano20k/sdram-clock-bridge-tests.
C = use "checks".
L = use "std/list".

here = "boards/tangnano20k/sdram".
out = "output/tangnano20k/sdram-clock-bridge-tests".

# Build one testbench with its parameters, run it, keep its log, and require a PASS line.
simulate name top sources parameters =
  executable = "{out}/{name}";
  _ = C.must (List.concat [["iverilog", "-g2012", "-s", top, "-o", executable],
    L.concatMap (fn (key, value) -> ["-P", "{top}.{key}={value}"]) parameters, sources]) 0;
  (status, printed, complained) = C.run ["vvp", executable] 60000;
  _ = writeNow "{out}/{name}.log" "{printed}{complained}";
  _ = C.need (status == 0) "{printed}{complained}";
  _ = C.need (String.contains "PASS:" printed) printed;
  C.echo printed.

# Half periods of the CPU and memory clocks and the memory clock's phase, in nanoseconds.
bridgeCases = [
  ("108-54-p17", "4.62962963", "9.25925926", "1.7"),
  ("108-54-p63", "4.62962963", "9.25925926", "6.3"),
  ("96-48-p21", "5.20833333", "10.41666667", "2.1"),
  ("unrelated", "5.137", "9.417", "2.091"),
  ("memory-faster", "8.713", "3.619", "0.713")].

# Reuse the independently developed command/pin oracle and its bank/row/mask/refresh
# acceptance suite. The generated wrapper inserts only the CDC and a distinct CPU clock; the
# oracle and its expected memory remain unchanged. Each edit must find exactly one place.
edits = [
  ("localparam real HALF_PERIOD=500000000.0/FREQ;",
   "localparam real HALF_PERIOD=500000000.0/108000000;\n localparam real MEM_HALF_PERIOD=500000000.0/FREQ;"),
  ("wire phase_clk=~clk;",
   "reg mem_clk=0;initial begin #1.7;forever #(MEM_HALF_PERIOD)mem_clk=~mem_clk;end\n wire phase_clk;assign #(1000000000.0/FREQ*135.0/360.0)phase_clk=mem_clk;"),
  ("sdram_burst_memory #(.FREQ(FREQ)) dut(", "wire mem_req,mem_write,mem_ready,mem_done,mem_valid;
 wire [20:0]mem_address;wire [31:0]mem_wdata,mem_rdata;
 wire [3:0]mem_mask;wire [1:0]mem_index;
 sdram_clock_bridge bridge(
  .cpu_clk(clk),.cpu_reset(reset),.cpu_req(req),.cpu_write(write),.cpu_address(address),
  .cpu_wdata(wdata),.cpu_mask(mask),.cpu_ready(ready),.cpu_done(done),.cpu_rdata(rdata),
  .cpu_word_valid(word_valid),.cpu_word_index(word_index),
  .mem_clk(mem_clk),.mem_reset(reset),.mem_req(mem_req),.mem_write(mem_write),
  .mem_address(mem_address),.mem_wdata(mem_wdata),.mem_mask(mem_mask),
  .mem_ready(mem_ready),.mem_done(mem_done),.mem_rdata(mem_rdata),
  .mem_word_valid(mem_valid),.mem_word_index(mem_index));
 sdram_burst_memory #(.FREQ(FREQ)) dut("),
  ("  .clk(clk),.clk_sdram(phase_clk),.reset(reset),.req(req),.write(write),
  .address(address),.wdata(wdata),.mask(mask),.ready(ready),.done(done),.rdata(rdata),
  .word_valid(word_valid),.word_index(word_index),", "  .clk(mem_clk),.clk_sdram(phase_clk),.reset(reset),.req(mem_req),.write(mem_write),
  .address(mem_address),.wdata(mem_wdata),.mask(mem_mask),.ready(mem_ready),.done(mem_done),.rdata(mem_rdata),
  .word_valid(mem_valid),.word_index(mem_index),"),
  ("if(wait_cycles>40)", "if(wait_cycles>160)"),
  # Posted writes may complete on consecutive clocks; each completion must still match
  # exactly one accepted request.
  ("  if(!reset && done && previous_done)$fatal(1,\"duplicate completion pulse\");",
   "  if(!reset && done)begin
   if(completions>=acceptances)$fatal(1,\"duplicate completion pulse\");
   completions=completions+1;
  end"),
  # A posted write completes in the clock after its acceptance, before the response loop's
  # first sample.
  ("   else operations_read=operations_read+1;
   @(negedge clk);req=0;", "   else operations_read=operations_read+1;
   posted=done;
   @(negedge clk);req=0;"),
  ("   begin: response
    while(1)begin
     @(posedge clk);#1;wait_cycles=wait_cycles+1;", "   begin: response
    if(posted)begin if(!wr)$fatal(1,\"read completed on acceptance\");disable response;end
    while(1)begin
     @(posedge clk);#1;wait_cycles=wait_cycles+1;"),
  ("  integer beats,wait_cycles;
  begin", "  integer beats,wait_cycles;reg posted;
  begin"),
  (" reg previous_done=0;", " reg previous_done=0;integer acceptances=0,completions=0;
 always @(posedge clk)if(!reset && req && ready)acceptances=acceptances+1;"),
  ("wait(ready);", "wait(mem_ready);"),
  ("repeat(REFRESH_INTERVAL*3+30)", "repeat(REFRESH_INTERVAL*7+60)"),
  ("wait(!ready);read_line", "wait(!mem_ready);read_line")].

>! _ = C.folder out;
   _ = List.map (fn (name, cpu, memory, phase) ->
       simulate name "clock_bridge_tb" ["{here}/clock_bridge.v", "{here}/clock_bridge_tb.v"]
         [("CPU_HALF", cpu), ("MEM_HALF", memory), ("MEM_PHASE", phase)]) bridgeCases;
   edited = List.fold (fn source (old, new) -> C.replaceOnce old new source) (readPath "{here}/burst_memory_tb.v") edits;
   generated = "{out}/burst_clock_bridge_tb.v";
   _ = writeNow generated (String.replace "PASS: %0d MHz SDRAM pins" "PASS: 108 MHz CPU CDC / %0d MHz SDRAM pins" edited);
   _ = List.map (fn (label, tac) ->
       simulate "pins-108-54-p135-tac{label}" "burst_memory_tb"
         ["{here}/clock_bridge.v", "{here}/sdram.v", "{here}/burst_memory.v", generated]
         [("FREQ", "54000000"), ("TAC_NS", tac)]) [("0", "0.0"), ("6", "6.0")];
   Unit.
