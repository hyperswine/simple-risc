# Intent: what the simulated performance run rests on, as a library for run_perf.sol and its
# tests: making Clash's Verilog safe for a SystemVerilog parser, checking that a generated
# top exports the observation ports a measurement needs, reading the PERF counters a run
# prints, and the identities that let every measured cycle be attributed to one cause.
#
# A run whose counters are missing, repeated or inconsistent is an error (Err), not a result.
C = use "checks".
L = use "std/list".
Str = use "std/string".
Map = use "std/map".
J = use "std/jsondoc".

isWord c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95.
isDigit c = c >= 48 and c <= 57.
lead keep text = String.slice text 0 (List.len (L.takeWhile keep (Str.codes text))).
past count text = String.slice text count (String.len text).
allOf keep text = text != "" and String.len (lead keep text) == String.len text.

# --- Verilog identifiers that SystemVerilog reserves ---
# Clash emits legal Verilog identifiers that Verilator, parsing as SystemVerilog, rejects.
# A top-level value is worked out at each use, so svSafe makes this table once and hands it on.
reservedWords _ = List.fold (fn all word -> Map.insert word True all) Map.strings (String.words "new byte bit logic int do final type ref this string unique priority break continue return void shortint longint chandle class package import export context bind alias const static automatic local virtual extends super null inside dist solve before wait_order randomize with matches tagged interface modport program property sequence cover assert assume expect clocking constraint covergroup coverpoint cross bins binsof illegal_bins ignore_bins first_match throughout within intersect join_any join_none forkjoin struct union enum typedef packed var rand randc pure protected foreach endclass endpackage").

# The runs of a line, each all identifier characters or all others, in order.
runs line =
  count = String.len line;
  starts = case List.fold (fn state place -> case state of (last, found) -> (case place of (at, code) ->
      (kind = if isWord code then 1 else 0; if kind == last then state else (kind, (at, kind) :: found)))) (2, []) (L.indexed (Str.codes line)) of (_, found) -> found;
  case List.fold (fn state start -> case state of (end, pieces) -> (case start of (at, kind) -> (at, (kind == 1, String.slice line at end) :: pieces))) (count, []) starts of (_, pieces) -> pieces.

# One line with each reserved identifier renamed NAME_sv, unless a "(" follows it (white
# space allowed between, on later lines too): (the line, the first character of it that is
# not white space, or `following` when it has none).
safeLine reserved line following = case List.fold (fn state run -> case state of (next, pieces) -> (case run of (word, text) ->
    if word then (String.slice text 0 1, (if Map.member text reserved and next != "(" then "{text}_sv" else text) :: pieces)
    else (case Str.trimLeft text of "" -> (next, text :: pieces) | shown -> (String.slice shown 0 1, text :: pieces)))) (following, []) (L.reverse (runs line)) of
  (next, pieces) -> (String.join "" pieces, next).
# Only a line that holds one of the reserved words is taken apart; for the others the first
# character is all that is needed (a generated CPU has tens of thousands of lines and a
# handful of such identifiers). `present` are the reserved words found anywhere in the text.
svSafe text =
  reserved = reservedWords Unit;
  present = List.filter (fn word -> String.contains word text) (List.map (fn pair -> case pair of (word, _) -> word) (Map.entries reserved));
  case List.fold (fn state line -> case state of (following, done) ->
      if List.any (fn word -> String.contains word line) present then (case safeLine reserved line following of (safe, next) -> (next, safe :: done))
      else (case Str.trimLeft line of "" -> (following, line :: done) | shown -> (String.slice shown 0 1, line :: done))) ("", []) (L.reverse (Str.split "\n" text)) of
    (_, done) -> String.join "\n" done.

# `old` replaced by `new` wherever no identifier character follows it: (the text, how many).
retimed old new text = case Str.split old text of
    [] -> (text, 0)
  | first :: rest -> (case List.fold (fn state piece -> case state of (done, count) ->
        if (case Str.codes (String.slice piece 0 1) of code :: _ -> isWord code | [] -> False) then (piece :: (old :: done), count) else (piece :: (new :: done), count + 1)) ([first], 0) rest of
      (done, count) -> (String.join "" (L.reverse done), count)).

# --- observation ports ---
observationPorts = ["commit", "word", "pc", "next_pc", "issue", "fetch_pc", "empty", "redirect"].
slotPorts = ["slot", "fetch_port_blocked"].
splitPorts = ["hazard", "redirect_kind"].

isRange word = String.startsWith "[" word and Str.endsWith "]" word and (case Str.split ":" (String.slice word 1 (String.len word - 1)) of [high, low] -> allOf isDigit high and allOf isDigit low | _ -> False).
endsOutput word = Str.endsWith "output" word and (case L.last (Str.codes (String.slice word 0 (String.len word - 6))) of Some code -> not (isWord code) | None -> True).
observeStep state word = case state of (stage, ranged, found) ->
  if stage > 0 and String.startsWith "observe_" word then (0, False, (lead isWord (past 8 word), ranged) :: found)
  else if stage == 1 and word == "wire" then (2, False, found)
  else if (stage == 1 or stage == 2) and isRange word then (3, True, found)
  else if endsOutput word then (1, False, found)
  else (0, False, found).
# Every "output [wire] [[h:l]] observe_NAME" of the sources, as (NAME, whether it has a range).
observed sources = case List.fold (fn state text -> List.fold observeStep state (String.words text)) (0, False, []) sources of (_, _, found) -> found.
lacking names sources = (seen = observed sources; List.filter (fn name -> not (List.any (fn port -> case port of (found, _) -> found == name) seen)) names).

# Refuse ordinary or stale generated tops before compiling a testbench.
requireObservations sources = case lacking observationPorts sources of [] -> Ok Unit | missing -> Err "generate SdramPipelineObserved for simulation; missing observation ports: {String.join ", " missing}".
requireSlotObservations sources = case lacking slotPorts sources of [] -> Ok Unit | missing -> Err "regenerate SdramPipelineObserved; missing stall-breakdown ports: {String.join ", " missing}".
requireSplitObservations sources = case lacking splitPorts sources of [] -> Ok Unit | missing -> Err "regenerate SdramPipelineObserved; missing split ports: {String.join ", " missing}".
# Cores with an assembly-stage correction export it; older ones do not.
frontPort sources = List.any (fn text -> List.any (fn port -> case port of (name, ranged) -> name == "front_redirect" and not ranged) (observed [text])) sources.

# --- counters ---
value key metrics = case L.find (fn pair -> case pair of (name, _) -> name == key) metrics of Some (_, count) -> count | None -> 0.
has key metrics = List.any (fn pair -> case pair of (name, _) -> name == key) metrics.

# The key=digits pairs of a line, in order.
pairsOn line = case Str.split "=" line of
    [] -> []
  | first :: rest -> (case List.fold (fn state piece -> case state of (before, found) ->
        (key = String.join "" (List.map (fn code -> Str.fromCodes [code]) (L.reverse (L.takeWhile isWord (L.reverse (Str.codes before)))));
         digits = lead isDigit piece;
         if key != "" and digits != "" then (past (String.len digits) piece, (key, unwrap (Str.toInt digits)) :: found) else (piece, found))) (first, []) rest of
      (_, found) -> L.reverse found).

required = ["cycles", "held", "fills", "code_fills", "window_cycles", "window_held", "window_fills", "window_writes", "held_read_miss", "held_write_full"].

# The counters of a run's output, in the order printed. The run must show the start marker
# and the successful end marker once each, in that order, and must not have reached its limit.
parseMetrics output start end =
  lines = String.lines output;
  place = fn marker -> List.fold (fn found pair -> case pair of (at, line) -> if found < 0 and line == marker then at else found) (0 - 1) (L.indexed lines);
  counters = List.fold (fn state pair -> case state of
      Err why -> Err why
    | Ok found -> (case pair of (key, count) -> if has key found then Err "duplicate performance counter: {key}" else Ok ((key, count) :: found)))
    (Ok []) (L.concatMap (fn line -> if String.startsWith "PERF " line then pairsOn line else []) lines);
  if List.len (List.filter (fn line -> line == start) lines) != 1 or List.len (List.filter (fn line -> line == end) lines) != 1 then Err "benchmark requires exactly one start and successful end marker"
  else if place start >= place end or String.contains "PERF LIMIT reached" output or List.any (fn line -> line == "FPR EXIT 1") lines then Err "benchmark failed or reached its simulation limit"
  else (case counters of
      Err why -> Err why
    | Ok found -> (
        metrics = L.reverse found;
        if not (List.all (fn key -> has key metrics) required) or value "window_cycles" metrics <= 0 then Err "missing counters or empty measurement window"
        else if not (0 <= value "window_held" metrics and value "window_held" metrics <= value "window_cycles" metrics and value "window_cycles" metrics <= value "cycles" metrics) then Err "inconsistent performance counters"
        else Ok metrics)).

share : Int -> Int -> F64 .
share count total = F64.ofInt (100 * count) / F64.ofInt total.

# --- where the cycles go ---
# Exclusive issue-slot causes (perf_tb.v NAMED_SLOT_OBSERVATIONS), in display order.
slotCauses = [("slot_issue", "issued into E1"), ("slot_load_wait", "behind a load in M"), ("slot_mul_wait", "behind a multiply in M"),
  ("slot_other_wait", "behind another M wait"), ("slot_port_conflict", "E2 load blocked by an M store"), ("slot_hazard", "operand hazard in decode"),
  ("slot_restart", "restart cycle (redirect/handover/fence)"), ("slot_frontend_refill", "front end refilling after restart"),
  ("slot_frontend_other", "front end empty, other"), ("slot_slow", "outside the pipeline (ROM/trap phases)"), ("slot_other", "unclassified")].

# Check the slot identity and give (key, label, cycles, percent) rows. Every unheld measured
# cycle carries exactly one cause, so the causes plus window_held must equal window_cycles.
stallBreakdown metrics =
  total = List.fold (fn sum cause -> case cause of (key, _) -> sum + value key metrics) (value "window_held" metrics) slotCauses;
  cycles = value "window_cycles" metrics;
  if not (List.all (fn cause -> case cause of (key, _) -> has key metrics) slotCauses) then Err "missing stall-breakdown counters"
  else if total != cycles then Err "slot causes plus held ({total}) differ from window cycles ({cycles})"
  else Ok (List.map (fn row -> case row of (key, label) -> (key, label, value key metrics, share (value key metrics) cycles)) (("window_held", "cache holds the core") :: slotCauses)).

row label count percent = "  {Str.padRight 42 " " label} {Str.padLeft 13 " " (C.grouped count)} {Str.padLeft 6 " " (C.fixed 2 percent)}%".
formatBreakdown rows metrics =
  commits = value "window_pipeline_commits" metrics;
  String.join "\n" (List.concat [["STALL BREAKDOWN (share of measured cycles)"],
    List.map (fn entry -> case entry of (_, label, count, percent) -> row label count percent) rows,
    ["  commits {C.grouped commits}  IPC {C.fixed 3 (F64.ofInt commits / F64.ofInt (value "window_cycles" metrics))}  wrong-path issues {C.grouped (value "slot_issue" metrics - commits)}  fetch port blocked {C.grouped (value "fetch_port_blocked" metrics)} cycles"]]).

hazardStages = ["E1", "E2", "M"].
hazardKinds = ["load", "shift", "multiply", "plain"].
redirectKinds = ["straddle refetch (BTB alias)", "branch predicted taken, not taken", "branch taken, not predicted", "branch taken, wrong predicted target",
  "jal", "return (jalr x0, ra/t0)", "other jalr", "non-control BTB alias"].
upTo count = L.takeWhile (fn i -> i < count) (List.range 0 count).
named i names = case L.get i names of Some name -> name | None -> "".

# Check the split identities and give hazard and redirect rows as (label, cycles, percent).
# Hazard causes partition slot_hazard (code 15, no producer found, must be zero; so must the
# unused codes 12 to 14) and redirect kinds partition window_redirects.
splitBreakdown metrics =
  hazard = fn i -> value "hazard_{i}" metrics;
  redirect = fn i -> value "redirect_kind_{i}" metrics;
  cycles = value "window_cycles" metrics;
  redirects = value "window_redirects" metrics;
  if not (List.all (fn i -> has "hazard_{i}" metrics) (upTo 16) and List.all (fn i -> has "redirect_kind_{i}" metrics) (upTo 8)) then Err "missing split counters"
  else if List.fold (fn sum i -> sum + hazard i) 0 (upTo 16) != value "slot_hazard" metrics then Err "hazard causes differ from slot_hazard"
  else if List.any (fn i -> hazard i != 0) [12, 13, 14, 15] then Err "hazard cycles with no matching producer"
  else if List.fold (fn sum i -> sum + redirect i) 0 (upTo 8) != redirects then Err "redirect kinds differ from window_redirects"
  else Ok (List.map (fn i -> ("{named (i / 4) hazardStages} {named (i % 4) hazardKinds}", hazard i, share (hazard i) cycles)) (upTo 12),
           List.map (fn i -> (named i redirectKinds, redirect i, share (redirect i) (if redirects < 1 then 1 else redirects))) (upTo 8)).

formatSplit hazards redirects metrics =
  lengths = List.map (fn i -> (i, value "restart_length_{i}" metrics)) (upTo 17);
  total = List.fold (fn sum pair -> case pair of (_, count) -> sum + count) 0 lengths;
  weighted = List.fold (fn sum pair -> case pair of (i, count) -> sum + i * count) 0 lengths;
  String.join "\n" (List.concat [["HAZARD PRODUCERS (share of measured cycles)"],
    L.concatMap (fn entry -> case entry of (label, count, percent) -> if count != 0 then [row label count percent] else []) hazards,
    ["REDIRECT KINDS (share of redirects)"],
    List.map (fn entry -> case entry of (label, count, percent) -> row label count percent) redirects,
    if total == 0 then [] else ["RESTART TO FIRST ISSUE: {C.grouped total} restarts, mean {C.fixed 2 (F64.ofInt weighted / F64.ofInt total)} cycles; {String.join " " (L.concatMap (fn pair -> case pair of (i, count) -> if count != 0 then ["{i}{if i == 16 then "+" else ""}:{count}"] else []) lengths)}"]]).

# --- the measured part of results.json ---
# What a run's output measures, or why it measures nothing: the counters, the breakdowns
# asked for, and the fields results.json takes from them (in its order). `cpu` is the CPU
# clock in MHz.
measure : String -> String -> String -> F64 -> Bool -> Bool -> Result { metrics : List (String, Int), rows : List (String, String, Int, F64), hazards : List (String, Int, F64), redirects : List (String, Int, F64), fields : List (String, J.Json) } String .
measure output start end cpu stall split = case parseMetrics output start end of
    Err why -> Err why
  | Ok metrics -> (case (if stall then stallBreakdown metrics else Ok [], if split then splitBreakdown metrics else Ok ([], [])) of
        (Err why, _) -> Err why
      | (_, Err why) -> Err why
      | (Ok rows, Ok (hazards, redirects)) -> (
          cycles = value "window_cycles" metrics;
          counts = fn entries -> J.JObj (List.map (fn entry -> case entry of (label, count, _) -> (label, J.JNum count)) entries);
          Ok { metrics = metrics, rows = rows, hazards = hazards, redirects = redirects, fields = List.concat [
            [("metrics", J.JObj (List.map (fn pair -> case pair of (key, count) -> (key, J.JNum count)) metrics)),
             ("measured_us", J.JReal (C.real (F64.ofInt cycles / cpu))), ("held_percent", J.JReal (C.real (share (value "window_held" metrics) cycles)))],
            if stall then [("stall_breakdown", J.JObj (List.map (fn entry -> case entry of (key, _, count, percent) ->
              (key, J.JObj [("cycles", J.JNum count), ("percent", J.JReal (C.real (unwrap (Try.parseF64 (C.fixed 4 percent)))))])) rows))] else [],
            if split then [("hazard_producers", counts hazards), ("redirect_kinds", counts redirects)] else []] })).
