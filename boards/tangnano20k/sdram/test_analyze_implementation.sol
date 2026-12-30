# Intent: exercise the structural evidence extraction (implementation.sol) against the
# committed vendor reports of docs/evidence/2026-10-28-control-area/mru-ram, and its small
# readers against lines written here. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/test_analyze_implementation.sol
#
# What each test catches is in its name. The digest of the whole report is the one
# analyze_implementation.py gave for the same three files (without the input paths): any
# drift in what is read from a netlist or a timing report shows there first.
I = use "implementation".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Map = use "std/map".
Test = use "std/test".

evidence = "docs/evidence/2026-10-28-control-area/mru-ram".
scratch = "output/tangnano20k/analyze-implementation-tests".

same name found wanted = Test.equal name wanted found.
within path doc = case J.path path doc of Ok value -> J.render value | Err _ -> "absent".
items value = case J.items value of Ok all -> all | Err _ -> [].
# The cell type at the last hop of the first detailed path, or "absent".
lastHopCell report = case J.get "detailed_setup_paths" report of
    Ok all -> (case items all of first :: _ -> (case J.get "hops" first of Ok hops -> (case L.last (items hops) of Some hop -> within ["cell", "cell_type"] hop | None -> "absent") | Err _ -> "absent") | [] -> "absent")
  | Err _ -> "absent".
refusal result = case result of Ok _ -> "accepted" | Err why -> why.

# The cells and ports of a few netlist lines, as the reader keeps them.
lines = "module small (\n  a,\n  q\n);\ninput a;\n  DFFE r_s0 (\n    .Q(q[0]),\n    .D(a),\n    .CE(go) \n);\n  DFFE \\c$r_s1  (\n    .Q(q[1]),\n    .D(a),\n    .CE(go )\n);\n  DFF plain_s0 (\n    .Q(p),\n    .D(a) \n);\n  DFFE once_s0 (\n    .Q(o),\n    .CE(rare) \n);\n  LUT2 f_s0 (\n    .F(go),\n    .I0(a),\n    .I1(p) \n);\ndefparam f_s0.INIT=4'h8;\nendmodule /* small */\n".
small = I.netlist (List.fold (fn all key -> Map.insert key True all) Map.strings ["I small\tf_s0", "I small\tc$r_s1", "D small\tgo"]) lines.

# The committed netlist is kept compressed; it is unpacked here, before the statement that reads it.
>! _ = C.must ["rm", "-rf", scratch] 0;
   _ = C.folder scratch;
   C.must ["sh", "-c", "gunzip -c \"$1\" > \"$2\"", "sh", "{evidence}/sdram_test.vg.gz", "{scratch}/netlist.v"] 0.

>! timing = readPath "{evidence}/sdram_test.tr";
   utilization = readPath "{evidence}/sdram_test.rpt.txt";
   netlist = readPath "{scratch}/netlist.v";
   paths = case I.setupDetails timing of Ok found -> found | Err _ -> [];
   whole = I.analyzeText netlist timing utilization;
   report = case whole of Ok analysis -> I.reportJson analysis [] [] | Err why -> J.JStr why;
   # Gowin reports half-DSP use after the multiplier restructuring.
   halved = String.join "\n" (List.map (fn line -> if String.startsWith "DSP" (String.trim line) then String.replace "3/24" "3.5/24" line else line) (String.lines utilization));
   fractional = case I.analyzeText netlist timing halved of Ok analysis -> I.reportJson analysis [] [] | Err why -> J.JStr why;
   enables = case J.path ["synthesized_modules", "sdram_pipeline_risc", "clock_enable_nets"] fractional of Ok nets -> (case J.items nets of Ok items -> items | Err _ -> []) | Err _ -> [];

   generated = "reg [31:0] payload = 0;\n";
   layout = "[\{\"type\": \"Example\", \"bits\": 32, \"fields\": [\{\"name\": \"control\", \"low\": 0, \"high\": 0}, \{\"name\": \"data\", \"low\": 1, \"high\": 31}]}]";
   cell = fn net -> { kind = "DFFE", instance = "r", raw = "r", ports = [("Q", net)], init = None };
   found = Map.insert (I.hopKey "core/r/Q") (cell "payload[0]") (Map.insert (I.hopKey "core/s/D") (cell "\\payload [31]") (Map.insert (I.hopKey "core/t/D") (cell "payload[32]") Map.strings));
   attributed = I.attribute found [("core/r/Q", "core/s/D")] generated layout ["payload=Example"];

   Script.exit (Test.run [
     same "paths: all 25 detailed setup paths are read" (List.len paths) 25,
     same "paths: the physical endpoint pin is kept, so CE endpoints are told from D ones" (List.len (List.filter (fn path -> path.pin == "CE") paths)) 14,
     same "paths: the first path's endpoint and route delay" (List.map (fn path -> (path.endpoint, J.render path.route)) (List.take 1 paths)) [("cache/entry_mru_s0/D", "12.917")],
     Test.that "paths: every path starts at its launching Q, not on the clock route" (List.all (fn path -> case L.head path.hops of Some hop -> hop.kind == "tC2Q" | None -> False) paths),
     Test.that "paths: a RAM address pin is an endpoint pin too" (List.any (fn path -> String.startsWith "B[" path.pin) paths),
     same "paths: a report without the cell/route/C2Q statistics is refused"
       (refusal (I.setupDetails (String.replace "Arrival Data Path Delay:" "Removed statistics:" timing))) "setup path lacks cell/route/C2Q statistics",
     same "paths: a report without the setup analysis is refused" (refusal (I.setupDetails "3.1.1 Setup Paths Table\n")) "missing the setup analysis report",

     same "report: the whole report is the one analyze_implementation.py wrote for this build"
       (C.digest (C.pyJson 0 report + "\n")) "0becd705721d3518fa55bc3a1d205698346a1b0ed5818fafc85e3032607affbb",
     same "report: a fractional DSP count is read as it is" (within ["resources", "DSP", "used"] fractional, within ["resources", "DSP", "available"] fractional) ("3.5", "24"),
     Test.that "report: the core's registers are counted on their clock-enable nets"
       (List.fold (fn sum net -> sum + (case J.get "register_loads" net of Ok loads -> (case J.num loads of Ok n -> n | Err _ -> 0) | Err _ -> 0)) 0 enables > 1000),
     same "report: the busiest clock-enable net comes first" (List.map (fn net -> within ["net"] net) (List.take 1 enables)) ["\"machine_0_50_9\""],
     Test.that "report: the last hop of the first path has its cell" (lastHopCell report != "absent"),
     same "report: a missing resource line is refused" (refusal (I.analyzeText netlist timing (String.replace "BSRAM" "BSRAN" utilization))) "missing resource: BSRAM",

     same "netlist: cells by type, flip-flops and look-up tables of a module"
       (case small of ((name, entry) :: _, _) -> (name, within ["cells"] entry, within ["flip_flops"] entry, within ["lut_primitives"] entry) | _ -> ("", "", "", ""))
       ("small", "\{\"DFFE\":3,\"DFF\":1,\"LUT2\":1}", "4", "1"),
     same "netlist: clock-enable nets by registers loaded, a net named with a space after it included; a flip-flop without CE is not counted"
       (case small of ((_, entry) :: _, _) -> within ["clock_enable_nets"] entry | _ -> "") "[\{\"net\":\"go\",\"register_loads\":2},\{\"net\":\"rare\",\"register_loads\":1}]",
     same "netlist: a wanted cell keeps its ports in order and its INIT; an escaped name is found without the escape"
       (case small of (_, kept) -> (J.render (I.cellJson (Map.get "I small\tf_s0" kept)), J.render (I.cellJson (Map.get "I small\tc$r_s1" kept))))
       ("\{\"cell_type\":\"LUT2\",\"instance\":\"f_s0\",\"ports\":\{\"F\":\"go\",\"I0\":\"a\",\"I1\":\"p\"},\"init\":\"4'h8\"}",
        "\{\"cell_type\":\"DFFE\",\"instance\":\"c$r_s1\",\"ports\":\{\"Q\":\"q[1]\",\"D\":\"a\",\"CE\":\"go \"},\"init\":null}"),
     same "netlist: the driver of a net is the cell with it on Q, F or O" (case small of (_, kept) -> within ["instance"] (I.cellJson (Map.get "D small\tgo" kept))) "\"f_s0\"",
     same "netlist: two ports on a line, and a net that does not close on its line is left out"
       (L.reverse (I.portsOn "  .A(x), .B(y[1]) .C(\{a," [])) [("A", "x"), ("B", "y[1]")],
     same "netlist: a port given twice keeps its first place and its last net" (I.inOrder [("A", "new"), ("B", "b"), ("A", "old")]) [("A", "new"), ("B", "b")],
     same "netlist: INIT of a plain and of an escaped name; an INIT_RAM word is not an INIT"
       (I.initOf "defparam a_s0.INIT=8'hCA;", I.initOf "defparam \\c$a_s0 .INIT=8'hCA;", I.initOf "defparam m.INIT_RAM_00=256'h0;") (Some ("a_s0", "8'hCA"), Some ("\\c$a_s0", "8'hCA"), None),
     same "netlist: a port-list name and a port line do not open a cell" (I.cellOf "  cpu_lock", I.cellOf "    .I0(x),", I.cellOf "  LUT5 n_s1 (") (None, None, Some ("LUT5", "n_s1", "")),

     same "attribution: the first and last hop are given their fields; an escaped register name is read"
       (case attributed of Ok ([(source, destination)], bound) -> (within ["field"] source, within ["bit"] source, within ["field"] destination, within ["bit"] destination, List.len bound) | _ -> ("", "", "", "", 0))
       ("\"control\"", "0", "\"data\"", "30", 1),
     same "attribution: a generated register of another width is refused"
       (refusal (I.attribute found [("core/r/Q", "core/s/D")] "reg [30:0] payload = 0;\n" layout ["payload=Example"])) "generated register/layout width mismatch: payload=Example",
     same "attribution: a register that is not in the generated RTL is refused"
       (refusal (I.attribute found [("core/r/Q", "core/s/D")] "reg [31:0] payload2 = 0;\n" layout ["payload=Example"])) "generated register/layout width mismatch: payload=Example",
     same "attribution: a bit outside every field is refused"
       (refusal (I.attribute found [("core/r/Q", "core/t/D")] generated layout ["payload=Example"])) "mapped register bit outside source field layout"]).
