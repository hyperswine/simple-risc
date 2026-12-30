# Intent: exercise what the simulated performance run rests on (perf.sol): the gate on a
# run's counters, the cycle-attribution identities, the observation-port check, and the
# renaming that lets Verilator read Clash's Verilog. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/test_run_perf.sol
#
# What each test catches is in its name. The digests of the printed breakdowns and of the
# measured results are the ones run_perf.py gave for the committed run of
# docs/evidence/2026-10-30-split.
P = use "perf".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Test = use "std/test".

same name found wanted = Test.equal name wanted found.
refusal result = case result of Ok _ -> "accepted" | Err why -> why.
refused result = case result of Ok _ -> False | Err _ -> True.

output = "BEGIN\nanswer\nFPR EXIT 0\nPERF cycles=100 held=10 fills=3 code_fills=2 held_read_miss=8 held_write_full=2\nPERF window_cycles=80 window_held=9 window_fills=2 window_writes=4\n".
parsed text = P.parseMetrics text "BEGIN" "FPR EXIT 0".

# Counters with the given ones replaced or added.
with changes metrics = List.concat [changes, List.filter (fn pair -> case pair of (key, _) -> not (P.has key changes)) metrics].
without key metrics = List.filter (fn pair -> case pair of (name, _) -> name != key) metrics.

slots = with [("slot_issue", 50), ("slot_load_wait", 12), ("slot_frontend_refill", 9), ("fetch_port_blocked", 7), ("window_cycles", 80), ("window_held", 9), ("window_pipeline_commits", 45)]
  (List.map (fn cause -> case cause of (key, _) -> (key, 0)) P.slotCauses).
splits = with [("hazard_3", 6), ("hazard_7", 4), ("redirect_kind_1", 2), ("redirect_kind_5", 3), ("slot_hazard", 10), ("window_redirects", 5), ("window_cycles", 100)]
  (List.concat [List.map (fn i -> ("hazard_{i}", 0)) (P.upTo 16), List.map (fn i -> ("redirect_kind_{i}", 0)) (P.upTo 8)]).

evidence = "docs/evidence/2026-10-30-split".

>! log = readPath "{evidence}/run.log";
   recorded = unwrap (J.parse (readPath "{evidence}/results.json"));
   start = "DTREE BEGIN train=128 test=64 bins=8 depth=5 minLeaf=2";
   measured = P.measure log start "FPR EXIT 0" 48.0 True True;
   printed = case measured of Ok found -> (P.formatBreakdown found.rows found.metrics, P.formatSplit found.hazards found.redirects found.metrics) | Err why -> (why, why);
   fields = case measured of Ok found -> found.fields | Err _ -> [];
   field = fn key -> case L.find (fn pair -> case pair of (name, _) -> name == key) fields of Some (_, value) -> C.pyJson 0 value | None -> "absent";
   kept = fn key -> case J.get key recorded of Ok value -> C.pyJson 0 value | Err _ -> "not recorded";
   rows = case P.stallBreakdown slots of Ok found -> found | Err _ -> [];

   Script.exit (Test.run [
     same "gate: a complete bounded window is accepted" (case parsed output of Ok metrics -> P.value "window_cycles" metrics | Err _ -> 0 - 1) 80,
     same "gate: counters keep the order they were printed in" (case parsed output of Ok metrics -> List.map (fn pair -> case pair of (key, _) -> key) (List.take 3 metrics) | Err _ -> []) ["cycles", "held", "fills"],
     same "gate: a run without its start marker is refused" (refusal (parsed (String.replace "BEGIN\n" "" output))) "benchmark requires exactly one start and successful end marker",
     same "gate: a failing exit is refused" (refusal (parsed (String.replace "FPR EXIT 0" "FPR EXIT 1" output))) "benchmark requires exactly one start and successful end marker",
     same "gate: a run that reached its cycle limit is refused" (refusal (parsed (output + "PERF LIMIT reached\n"))) "benchmark failed or reached its simulation limit",
     same "gate: a failing exit beside a passing one is refused" (refusal (parsed (output + "FPR EXIT 1\n"))) "benchmark failed or reached its simulation limit",
     same "gate: an end marker before the start marker is refused" (refusal (parsed ("FPR EXIT 0\nBEGIN\n" + String.replace "BEGIN\nanswer\nFPR EXIT 0\n" "" output))) "benchmark failed or reached its simulation limit",
     Test.that "gate: two end markers are refused" (refused (parsed (output + "FPR EXIT 0\n"))),
     same "gate: an empty window is refused" (refusal (parsed (String.replace "window_cycles=80" "window_cycles=0" output))) "missing counters or empty measurement window",
     same "gate: more held cycles than cycles is refused" (refusal (parsed (String.replace "window_held=9" "window_held=90" output))) "inconsistent performance counters",
     same "gate: a counter printed twice is refused" (refusal (parsed (output + "PERF cycles=10\n"))) "duplicate performance counter: cycles",
     same "gate: a missing counter is refused" (refusal (parsed (String.replace "code_fills=2" "" output))) "missing counters or empty measurement window",
     same "gate: a marker inside a longer line is not the marker" (refusal (parsed (String.replace "BEGIN\n" "BEGIN again\n" output))) "benchmark requires exactly one start and successful end marker",
     same "gate: only PERF lines carry counters; a word before = with no digits after it is not one"
       (P.pairsOn "PERF a_b=12 c=x d=7z =9", case parsed (output + "note cycles=5\n") of Ok metrics -> P.value "cycles" metrics | Err _ -> 0) ([("a_b", 12), ("d", 7)], 100),

     same "stall: causes and holds cover every cycle" (List.map (fn row -> case row of (key, _, count, percent) -> (key, count, C.real percent)) (List.take 2 rows))
       [("window_held", 9, "11.25"), ("slot_issue", 50, "62.5")],
     same "stall: the shares add up to 100" (C.fixed 9 (List.fold (fn sum row -> case row of (_, _, _, percent) -> sum + percent) 0.0 rows)) "100.000000000",
     same "stall: a cycle with no cause is refused" (refusal (P.stallBreakdown (with [("slot_issue", 49)] slots))) "slot causes plus held (79) differ from window cycles (80)",
     Test.that "stall: a cycle counted twice is refused" (refused (P.stallBreakdown (with [("slot_hazard", 1)] slots)) and refused (P.stallBreakdown (with [("window_held", 10)] slots))),
     same "stall: a missing cause counter is refused" (refusal (P.stallBreakdown (without "slot_other" slots))) "missing stall-breakdown counters",

     same "split: hazards and redirects are partitioned" (case P.splitBreakdown splits of
         Ok (hazards, redirects) -> (L.concatMap (fn row -> case row of (label, count, _) -> if count != 0 then [(label, count)] else []) hazards, List.fold (fn sum row -> case row of (_, count, _) -> sum + count) 0 redirects, List.len hazards)
       | Err _ -> ([], 0, 0)) ([("E1 plain", 6), ("E2 plain", 4)], 5, 12),
     same "split: hazard causes that do not add up to slot_hazard are refused" (refusal (P.splitBreakdown (with [("hazard_3", 5)] splits))) "hazard causes differ from slot_hazard",
     same "split: redirect kinds that do not add up are refused" (refusal (P.splitBreakdown (with [("redirect_kind_5", 4)] splits))) "redirect kinds differ from window_redirects",
     same "split: a hazard with no producer is refused" (refusal (P.splitBreakdown (with [("hazard_3", 5), ("hazard_15", 1)] splits))) "hazard cycles with no matching producer",
     same "split: a hazard under an unused code is refused" (refusal (P.splitBreakdown (with [("hazard_3", 5), ("hazard_12", 1)] splits))) "hazard cycles with no matching producer",
     same "split: a missing kind counter is refused" (refusal (P.splitBreakdown (without "redirect_kind_7" splits))) "missing split counters",

     same "recorded run: the stall table is printed as run_perf.py printed it" (C.digest (case printed of (table, _) -> table)) "c04151fe857e50fe38e9ed99b23f32092f497ad5ea6ce67e6eb667c0c830449a",
     same "recorded run: the hazard and redirect tables are printed as run_perf.py printed them" (C.digest (case printed of (_, table) -> table)) "0ee383cf3bc0bbeb7d0c0e7c1c999f07a8db7673c7773eb4177b5484e31e2345",
     same "recorded run: every measured field is the recorded one"
       (List.map field ["metrics", "measured_us", "held_percent", "stall_breakdown", "hazard_producers", "redirect_kinds"])
       (List.map kept ["metrics", "measured_us", "held_percent", "stall_breakdown", "hazard_producers", "redirect_kinds"]),
     same "recorded run: the measured fields come in the recorded order" (List.map (fn pair -> case pair of (key, _) -> key) fields)
       ["metrics", "measured_us", "held_percent", "stall_breakdown", "hazard_producers", "redirect_kinds"],
     same "recorded run: without the breakdowns only the counters and rates are given"
       (case P.measure log start "FPR EXIT 0" 48.0 False False of Ok found -> List.map (fn pair -> case pair of (key, _) -> key) found.fields | Err _ -> []) ["metrics", "measured_us", "held_percent"],

     same "ports: an ordinary top cannot silently supply observations" (refusal (P.requireObservations ["module top(output clk); endmodule\n"]))
       "generate SdramPipelineObserved for simulation; missing observation ports: commit, word, pc, next_pc, issue, fetch_pc, empty, redirect",
     same "ports: wire, a range and a line break may stand between output and the name; a longer name is another port"
       (P.lacking ["commit", "word", "pc", "issue"] ["output wire observe_commit,\noutput wire [31:0] observe_word;\n  output\n  [31:0]\n  observe_pc_next, input observe_issue"]) ["pc", "issue"],
     same "ports: the ports may be spread over several files" (refusal (P.requireObservations
       ["output observe_commit, output [31:0] observe_word, output [31:0] observe_pc, output [31:0] observe_next_pc", "output observe_issue; output [31:0] observe_fetch_pc; output observe_empty; output observe_redirect;"])) "accepted",
     same "ports: a stale observed top is told which stall and split ports it lacks"
       (refusal (P.requireSlotObservations ["output [3:0] observe_slot;"]), refusal (P.requireSplitObservations ["output [3:0] observe_hazard;"]))
       ("regenerate SdramPipelineObserved; missing stall-breakdown ports: fetch_port_blocked", "regenerate SdramPipelineObserved; missing split ports: redirect_kind"),
     same "ports: the assembly-stage correction is seen only as a one-bit port"
       (P.frontPort ["output wire observe_front_redirect;"], P.frontPort ["output [1:0] observe_front_redirect;"], P.frontPort ["output observe_front_redirects;"]) (True, False, False),

     same "renaming: reserved identifiers are renamed, except where a bracket follows, also on a later line"
       (P.svSafe "wire new;\nassign byte = new (x) + bit\n  (3) + logic_1 + \\type ;\nint") "wire new_sv;\nassign byte_sv = new (x) + bit\n  (3) + logic_1 + \\type_sv ;\nint_sv",
     same "renaming: text without reserved identifiers is unchanged, white space and empty lines included" (P.svSafe "  assign a = b;\n\n\tendmodule\n") "  assign a = b;\n\n\tendmodule\n",
     same "simulation copy: a constant is replaced only where it is the whole number" (P.retimed "10'd867" "10'd31" "a = 10'd867; b = 10'd8670; c = 10'd867") ("a = 10'd31; b = 10'd8670; c = 10'd31", 2),

     same "numbers: a clock in a folder name is written as Python's g format writes it" (List.map C.general [72.0, 49.5, 99.9936, 0.0001, 0.00001234567, 1234567.0, 999999.5, 100000.0]) ["72", "49.5", "99.9936", "0.0001", "1.23457e-05", "1.23457e+06", "1e+06", "100000"],
     same "numbers: a count is grouped in threes" (List.map C.grouped [0, 999, 1000, 136227643, 0 - 1234]) ["0", "999", "1,000", "136,227,643", "-1,234"]]).
