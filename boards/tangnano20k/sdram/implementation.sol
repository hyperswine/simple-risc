# Intent: read a Gowin build's netlist, timing report and utilization report into structural
# evidence, as a library for analyze_implementation.sol and its tests: resources used, cells
# and clock-enable nets of each synthesized module, the high-fanout nets with their drivers,
# and the worst setup paths hop by hop with the cell at each hop.
#
# Physical endpoint pins and per-hop evidence are kept, not just path names. A path ending
# at D and one ending at CE can have the same register name in the summary table; inferring
# enable depth from that table loses the distinction this analysis is meant to measure.
#
# A report that is malformed or incomplete is an error (Err), never a partial result.
# The netlist is read a line at a time and only the cells the timing report names are kept.
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Map = use "std/map".
Ord = use "std/order".

# --- text ---
isWord c = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95.
isDigit c = c >= 48 and c <= 57.
isNumber c = isDigit c or c == 46.
isSigned c = isNumber c or c == 45.
lead keep text = String.slice text 0 (List.len (L.takeWhile keep (Str.codes text))).
past count text = String.slice text count (String.len text).
allOf keep text = text != "" and String.len (lead keep text) == String.len text.
afterFirst marker text = case Str.split marker text of
    _ :: rest -> (case rest of [] -> None | _ -> Some (String.join marker rest))
  | [] -> None.
beforeFirst marker text = case Str.split marker text of first :: _ -> first | [] -> text.
afterLast marker text = case L.last (Str.split marker text) of Some piece -> piece | None -> text.
firstWord text = case String.words text of word :: _ -> word | [] -> "".
number text = case Try.parseF64 text of Ok x -> J.JReal (C.real x) | Err _ -> error "not a number in a report: {text}".
whole text = case Str.toInt text of Ok n -> n | Err _ -> error "not a whole number in a report: {text}".
firstOf pick items = List.fold (fn found item -> case found of Some _ -> found | None -> pick item) None items.

# Match a text against steps, in order: "#" takes a number ([0-9.]+) and keeps it, "~" takes
# one and drops it, "_" skips white space, anything else must be there as written.
step state what = case state of (ok, rest, kept) ->
  if not ok then state
  else if what == "#" or what == "~" then (case lead isNumber rest of
      "" -> (False, rest, kept)
    | digits -> (True, past (String.len digits) rest, if what == "#" then digits :: kept else kept))
  else if what == "_" then (True, Str.trimLeft rest, kept)
  else if String.startsWith what rest then (True, past (String.len what) rest, kept)
  else (False, rest, kept).
matched steps text = case List.fold step (True, text, []) steps of (ok, _, kept) -> if ok then Some (L.reverse kept) else None.

# --- the worst setup paths, hop by hop ---
hopOf line = case String.words line of
    [at, delay, kind, edge, fanout, location, node] ->
      (if kind == "tNET" or kind == "tINS" or kind == "tC2Q"
       then [{ arrival = number at, delay = number delay, kind = kind, edge = edge, fanout = whole fanout, location = location, node = node }]
       else [])
  | _ -> [].

# "From : x" at the start of a line.
labelled label block = firstOf (fn line ->
  if not (String.startsWith label line) then None
  else (rest = Str.trimLeft (past (String.len label) line);
        if String.startsWith ":" rest then (case firstWord (past 1 rest) of "" -> None | word -> Some word) else None)) (String.lines block).

statistics block = firstOf (fn piece -> matched ["#", " ", "~", "%,", "_", "route: ", "#", " ", "~", "%,", "_", "tC2Q: ", "#"] piece)
  (List.drop 1 (Str.split "Arrival Data Path Delay: (cell: " block)).

detail block = case afterFirst "Data Arrival Path:" block of
    None -> Err "setup path has no data arrival path"
  | Some arrival -> (
      # Clock-route hops precede the launching Q. Keep only the data path; a malformed or
      # incomplete report must not look successful.
      hops = L.dropWhile (fn hop -> hop.kind != "tC2Q") (L.concatMap hopOf (String.lines (beforeFirst "Data Required Path:" arrival)));
      case (L.last hops, statistics block, labelled "From" block, labelled "To" block, labelled "Slack" block, afterFirst "Logic Level: " block) of
          (None, _, _, _, _, _) -> Err "setup path has no launching Q"
        | (_, None, _, _, _, _) -> Err "setup path lacks cell/route/C2Q statistics"
        | (Some end, Some [cell, route, launch], Some source, Some destination, Some slack, Some levels) ->
            Ok { source = source, destination = destination, slack = number (lead isSigned slack), endpoint = end.node,
                 pin = afterLast "/" end.node, levels = whole (lead isDigit levels),
                 cell = number cell, route = number route, launch = number launch,
                 fanout = List.fold (fn most hop -> if hop.fanout > most then hop.fanout else most) 0 hops, hops = hops }
        | _ -> Err "setup path lacks its summary (From, To, Slack or Logic Level)").

# A line that is a path's heading: "Path" and a number, alone at the end of the line.
heading line =
  text = Str.trimRight line;
  digits = List.len (L.takeWhile isDigit (L.reverse (Str.codes text)));
  stem = String.slice text 0 (String.len text - digits);
  before = String.slice stem 0 (String.len stem - 4);
  digits > 0 and Str.endsWith "Path" stem and (case L.last (Str.codes before) of Some c -> not (isWord c) | None -> True).

setupDetails timing = case Str.split "3.3.1 Setup Analysis Report\n" timing of
    [_] -> Err "missing the setup analysis report"
  | pieces -> (
      section = beforeFirst "3.3.2 Hold Analysis Report" (afterLast "3.3.1 Setup Analysis Report\n" timing);
      blocks = case List.fold (fn state line -> case state of (open, lines, done) ->
          if heading line then (True, [], if open then String.join "\n" (L.reverse lines) :: done else done)
          else (open, line :: lines, done)) (False, [], []) (String.lines section) of
        (open, lines, done) -> L.reverse (if open then String.join "\n" (L.reverse lines) :: done else done);
      case List.fold (fn sofar block -> case sofar of Err why -> Err why | Ok paths -> (case detail block of Ok path -> Ok (path :: paths) | Err why -> Err why)) (Ok []) blocks of
          Err why -> Err why
        | Ok [] -> Err "missing detailed setup paths"
        | Ok paths -> Ok (L.reverse paths)).

# --- the netlist ---
# One cell: its type, its name with and without the escape, its ports in order.
cellJson cell = case cell of
    None -> J.JNull
  | Some item -> J.JObj [("cell_type", J.JStr item.kind), ("instance", J.JStr item.instance),
      ("ports", J.JObj (List.map (fn port -> case port of (name, net) -> (name, J.JStr net)) item.ports)),
      ("init", case item.init of Some value -> J.JStr value | None -> J.JNull)].

# The ports named on a line, newest first onto `found`: ".NAME(net)" with the net up to the
# first ")" on the line.
portAt line dot =
  rest = past (dot + 1) line;
  name = lead isWord rest;
  count = String.len name;
  inside = past (count + 1) rest;
  close = String.indexOf ")" inside;
  if count == 0 or String.slice rest count (count + 1) != "(" or close < 0 then None
  else Some ((name, String.slice inside 0 close), dot + count + close + 3).
portsOn line found = case Str.count "." line of
    0 -> found
  | 1 -> (case portAt line (String.indexOf "." line) of Some (port, _) -> port :: found | None -> found)
  | _ -> (case List.fold (fn state place -> case state of (resume, ports) -> (case place of (at, code) ->
        if code != 46 or at < resume then state
        else (case portAt line at of Some (port, next) -> (next, port :: ports) | None -> state))) (0, found) (L.indexed (Str.codes line)) of
      (_, ports) -> ports).

# What a port holds: the last net given for it.
portOf name ports = firstOf (fn port -> case port of (key, net) -> if key == name then Some net else None) ports.
# Ports as a dictionary keeps them: each name where it first stood, with its last net.
inOrder ports = List.fold (fn kept port -> case port of (name, net) ->
  if List.any (fn seen -> case seen of (key, _) -> key == name) kept
  then List.map (fn seen -> case seen of (key, old) -> if key == name then (key, net) else (key, old)) kept
  else L.append kept [port]) [] (L.reverse ports).

# "module NAME (".
moduleOf line =
  name = lead isWord (past 7 line);
  if String.startsWith "module " line and name != "" and String.startsWith "(" (Str.trimLeft (past (7 + String.len name) line)) then Some name else None.

# "  TYPE NAME (" opens a cell: (type, name, the rest of the line).
cellOf line =
  kind = lead isWord (past 2 line);
  after = past (2 + String.len kind) line;
  name = firstWord after;
  tail = Str.trimLeft (past (String.len name) (Str.trimLeft after));
  if kind == "" or name == "" or after == Str.trimLeft after then None
  else if String.startsWith "(" tail then Some (kind, name, past 1 tail)
  else (case L.reverse (Str.split "(" name) of
      last :: (first :: more) -> (case String.join "(" (L.reverse (first :: more)) of "" -> None | short -> Some (kind, short, "{last} {tail}"))
    | _ -> None).

# "defparam NAME.INIT=VALUE;": (name, value).
initOf line =
  name = firstWord (past 8 line);
  tail = Str.trimLeft (past (String.len name) (Str.trimLeft (past 8 line)));
  value = fn text -> beforeFirst ";" (Str.trimLeft text);
  if not (String.startsWith "defparam " line) or name == "" then None
  else if String.startsWith ".INIT" tail and String.startsWith "=" (Str.trimLeft (past 5 tail)) then Some (name, value (past 1 (Str.trimLeft (past 5 tail))))
  else if Str.endsWith ".INIT" name and String.len name > 5 and String.startsWith "=" tail then Some (String.slice name 0 (String.len name - 5), value (past 1 tail))
  else (case L.reverse (Str.split ".INIT=" name) of
      last :: (first :: more) -> (case String.join ".INIT=" (L.reverse (first :: more)) of "" -> None | short -> Some (short, value "{last}{past (String.len name) (Str.trimLeft (past 8 line))}"))
    | _ -> None).

bump kind counts = if List.any (fn pair -> case pair of (key, _) -> key == kind) counts
  then List.map (fn pair -> case pair of (key, count) -> if key == kind then (key, count + 1) else pair) counts
  else L.append counts [(kind, 1)].
countOf prefix counts = List.fold (fn sum pair -> case pair of (key, count) -> if String.startsWith prefix key then sum + count else sum) 0 counts.

moduleJson state =
  nets = L.sortWith (fn a b -> case a of (_, (countA, seenA)) -> (case b of (_, (countB, seenB)) ->
    if countA > countB then Ord.Less else if countA < countB then Ord.Greater else if seenA < seenB then Ord.Less else if seenA > seenB then Ord.Greater else Ord.Equal)) (Map.entries state.enables);
  J.JObj [("cells", J.JObj (List.map (fn pair -> case pair of (kind, count) -> (kind, J.JNum count)) state.counts)),
    ("flip_flops", J.JNum (countOf "DFF" state.counts)), ("lut_primitives", J.JNum (countOf "LUT" state.counts)),
    ("mux_primitives", J.JNum (countOf "MUX" state.counts)),
    ("clock_enable_nets", J.JArr (List.map (fn entry -> case entry of (net, (count, _)) -> J.JObj [("net", J.JStr net), ("register_loads", J.JNum count)]) nets))].

closeCell wanted state =
  name = Str.trimLeft state.raw;
  instance = past (List.len (L.takeWhile (fn c -> c == 92) (Str.codes name))) name;
  enables = if not (String.startsWith "DFF" state.kind) then state.enables else (case portOf "CE" state.ports of
      Some net -> Map.update (String.trim net) (fn seen -> case seen of Some (count, first) -> Some (count + 1, first) | None -> Some (1, state.order)) state.enables
    | None -> state.enables);
  keys = List.filter (fn key -> Map.member key wanted) (List.concat [["I {state.name}\t{instance}"],
    L.concatMap (fn output -> case portOf output state.ports of Some net -> ["D {state.name}\t{String.trim net}"] | None -> []) ["Q", "F", "O"]]);
  item = { kind = state.kind, instance = instance, raw = state.raw, ports = state.ports, init = None };
  { state | open = False, ports = [], counts = bump state.kind state.counts, enables = enables, order = state.order + 1,
            kept = List.concat [List.map (fn key -> (key, item)) (L.reverse keys), state.kept] }.

closeModule state =
  found = List.fold (fn all pair -> case pair of (key, item) -> Map.insert key { item | ports = inOrder item.ports, init = Map.get item.raw state.inits } all) state.found (L.reverse state.kept);
  { state | name = "", open = False, modules = (state.name, moduleJson state) :: state.modules, found = found, kept = [] }.

scan wanted state line =
  if state.name == "" then (case moduleOf line of
      Some name -> { state | name = name, open = False, ports = [], counts = [], enables = Map.strings, order = 0, inits = Map.strings, kept = [] }
    | None -> state)
  else if String.startsWith "endmodule" line then closeModule state
  else if state.open then (if String.startsWith ");" line then closeCell wanted state else { state | ports = portsOn line state.ports })
  else if String.startsWith "  " line then (case cellOf line of
      Some (kind, raw, rest) -> { state | open = True, kind = kind, raw = raw, ports = portsOn rest [] }
    | None -> state)
  else (case initOf line of Some (name, value) -> { state | inits = Map.insert name value state.inits } | None -> state).

# Every module of a netlist as (name, JSON), and the wanted cells by key: "I module\tinstance"
# for a cell by name, "D module\tnet" for the cell driving a net.
netlist wanted text =
  begin = { name = "", open = False, kind = "", raw = "", ports = [], counts = [], enables = Map.strings, order = 0, inits = Map.strings, kept = [], modules = [], found = Map.strings };
  state = Str.foldLines (scan wanted) begin text;
  (L.reverse state.modules, state.found).

# --- the reports ---
resource label text = firstOf (fn line ->
  rest = Str.trimLeft (past (String.len label) (Str.trimLeft line));
  entry = Str.trimLeft (past 1 rest);
  used = lead isDigit entry;
  part = if String.startsWith "." (past (String.len used) entry) then lead isDigit (past (String.len used + 1) entry) else "";
  figure = if part == "" then used else "{used}.{part}";
  if not (String.startsWith label (Str.trimLeft line)) or not (String.startsWith "|" rest) or used == "" then None
  else (case matched ["/", "#", "_", "|", "_", "#", "%"] (past (String.len figure) entry) of
      Some [available, percent] -> (if allOf isDigit available and allOf isDigit percent
        then Some (label, J.JObj [("used", number figure), ("available", J.JNum (whole available)), ("percent", J.JNum (whole percent))]) else None)
    | _ -> None)) (String.lines text).

fanoutRow line = case String.words line of
    [count, net, slack, delay] -> (if allOf isDigit count and allOf isNumber (if String.startsWith "-" slack then past 1 slack else slack) and allOf isNumber delay
      then [(net, whole count, number slack, number delay)] else [])
  | _ -> [].
pathRow line = case String.words line of
    [index, slack, source, destination, _, _, relation, _, delay] -> (if allOf isDigit index
      then [J.JObj [("number", J.JNum (whole index)), ("slack_ns", number slack), ("source", J.JStr source), ("destination", J.JStr destination),
                    ("relation_ns", number relation), ("delay_ns", number delay)]] else [])
  | _ -> [].
megahertz word = case Str.split "(MHz)" word of figure :: (_ :: _) -> (if allOf isNumber figure then Some figure else None) | _ -> None.
frequency timing = firstOf (fn line -> case String.words line of
    index :: ("clk_core" :: (target :: (fmax :: _))) -> (case (megahertz target, megahertz fmax) of
        (Some wanted, Some reached) -> (if allOf isDigit index and Str.endsWith "(MHz)" target then Some (wanted, reached) else None)
      | _ -> None)
  | _ -> None) (String.lines timing).

# Which module a report's scope names, and the cell a node belongs to.
scopeOf node = beforeFirst "/" node.
localOf node = case afterFirst "/" node of Some rest -> rest | None -> "".
hopKey node =
  scope = scopeOf node;
  owner = if scope == "core" then "sdram_pipeline_risc" else if scope == "cache" then "sdram_pipeline_cache" else if scope == "mem" then "sdram_burst_memory" else if scope == "pll" then "sdram_pll" else scope;
  local = localOf node;
  "I {owner}\t{case L.reverse (Str.split "/" local) of _ :: (first :: more) -> String.join "/" (L.reverse (first :: more)) | _ -> local}".
netKey net = case scopeOf net of
    "core" -> Some "D sdram_pipeline_risc\t{localOf net}"
  | "cache" -> Some "D sdram_pipeline_cache\t{localOf net}"
  | _ -> None.

hopJson found hop = J.JObj [("arrival_ns", hop.arrival), ("delay_ns", hop.delay), ("kind", J.JStr hop.kind), ("edge", J.JStr hop.edge),
  ("fanout", J.JNum hop.fanout), ("location", J.JStr hop.location), ("node", J.JStr hop.node), ("cell", cellJson (Map.get (hopKey hop.node) found))].
pathJson found path = J.JObj [("source", J.JStr path.source), ("destination", J.JStr path.destination), ("slack_ns", path.slack),
  ("endpoint", J.JStr path.endpoint), ("endpoint_pin", J.JStr path.pin), ("logic_levels", J.JNum path.levels),
  ("cell_ns", path.cell), ("route_ns", path.route), ("clock_to_q_ns", path.launch), ("max_data_fanout", J.JNum path.fanout),
  ("hops", J.JArr (List.map (hopJson found) path.hops))].

# The analysis of three texts. Ok is { head, paths, found, tail, logic, registers, fmax }:
# the report's fields before and after the detailed paths, those paths, the kept cells (for
# field attribution), and three figures for the summary line.
analyzeText netlistText timing utilization =
  resources = List.map (fn label -> (label, resource label utilization)) ["Logic", "Register", "CLS", "BSRAM", "DSP"];
  lacking = L.concatMap (fn pair -> case pair of (label, None) -> [label] | _ -> []) resources;
  fanout = L.concatMap fanoutRow (String.lines (beforeFirst "3.6 Route Congestions Report" (afterLast "3.5 High Fanout Nets Report\n" timing)));
  paths = L.concatMap pathRow (String.lines (beforeFirst "3.1.2 Hold Paths Table" (afterLast "3.1.1 Setup Paths Table\n" timing)));
  case (lacking, frequency timing, setupDetails timing) of
      (label :: _, _, _) -> Err "missing resource: {label}"
    | (_, None, _) -> Err "missing modules, high-fanout nets, setup paths or core Fmax"
    | (_, _, Err why) -> Err why
    | ([], Some (target, fmax), Ok detailed) -> (
        keys = List.concat [L.concatMap (fn path -> List.map (fn hop -> hopKey hop.node) path.hops) detailed,
                            L.concatMap (fn row -> case row of (net, _, _, _) -> (case netKey net of Some key -> [key] | None -> [])) fanout];
        wanted = List.fold (fn all key -> Map.insert key True all) Map.strings keys;
        used = fn label -> case firstOf (fn pair -> case pair of (key, Some (_, entry)) -> (if key == label then Some entry else None) | _ -> None) resources of
            Some entry -> (case J.get "used" entry of Ok figure -> J.render figure | Err _ -> "") | None -> "";
        case netlist wanted netlistText of (modules, found) ->
          if List.len modules == 0 or List.len fanout == 0 or List.len paths == 0 then Err "missing modules, high-fanout nets, setup paths or core Fmax"
          else Ok {
            head = [("resources", J.JObj (L.concatMap (fn pair -> case pair of (_, Some entry) -> [entry] | _ -> []) resources)),
                    ("synthesized_modules", J.JObj modules),
                    ("high_fanout", J.JArr (List.map (fn row -> case row of (net, count, slack, delay) -> J.JObj [
                      ("net", J.JStr net), ("fanout", J.JNum count), ("worst_slack_ns", slack), ("max_delay_ns", delay),
                      ("driver", cellJson (case netKey net of Some key -> Map.get key found | None -> None))]) fanout)),
                    ("setup_paths", J.JArr paths)],
            paths = detailed, found = found,
            tail = [("setup_endpoint_pins", J.JObj (List.map (fn pair -> case pair of (pin, count) -> (pin, J.JNum count)) (List.fold (fn counts path -> bump path.pin counts) [] detailed))),
                    ("target_mhz", number target), ("fmax_mhz", number fmax)],
            logic = used "Logic", registers = used "Register", fmax = fmax }).

# --- field attribution ---
# Bindings are an explicit analyst assertion about register ownership. Width checks against
# the exact generated RTL are mandatory; this does not infer ownership from an unstable
# generated name or prove whole-netlist equality.

# The N of the first "reg [N:0] REGISTER =" in generated RTL.
widthStep register state word = case state of (stage, top, found) ->
  if found >= 0 then state
  else if stage == 2 and (word == register or String.startsWith "{register}=" word) then (if word == register then (3, top, found) else (0, 0, top))
  else if stage == 3 and String.startsWith "=" word then (0, 0, top)
  else if stage == 1 and String.startsWith "[" word and Str.endsWith ":0]" word and allOf isDigit (String.slice word 1 (String.len word - 3)) then (2, whole (String.slice word 1 (String.len word - 3)), found)
  else if word == "reg" then (1, 0, found)
  else (0, 0, found).
widthOf register generated = Str.foldLines (fn found line ->
  if found >= 0 or not (String.contains register line) then found
  else (case List.fold (widthStep register) (0, 0, 0 - 1) (String.words line) of (_, _, top) -> top)) (0 - 1) generated.

text key doc = case J.get key doc of Ok value -> (case J.text value of Ok words -> words | Err _ -> error "layout: {key} is not text") | Err _ -> error "layout: no {key}".
count key doc = case J.get key doc of Ok value -> (case J.num value of Ok n -> n | Err _ -> error "layout: {key} is not a whole number") | Err _ -> error "layout: no {key}".

isGap c = c == 32 or (c >= 9 and c <= 13).
# "name[bit]" on a cell's Q port, with one leading escape dropped: (name, bit).
registerBit net =
  plain = if String.startsWith "\\" net then past 1 net else net;
  name = lead (fn c -> not (isGap c) and c != 91) plain;
  index = Str.trimLeft (past (String.len name) plain);
  digits = String.slice index 1 (String.len index - 1);
  if name != "" and String.startsWith "[" index and Str.endsWith "]" index and allOf isDigit digits then Some (name, whole digits) else None.

fieldOf bound cell = case cell of
    None -> Ok J.JNull
  | Some item -> (case portOf "Q" item.ports of
        None -> Ok J.JNull
      | Some net -> (case registerBit net of
            None -> Ok J.JNull
          | Some (name, bit) -> (case firstOf (fn pair -> case pair of (register, layout) -> if register == name then Some layout else None) bound of
                None -> Ok J.JNull
              | Some layout -> (case firstOf (fn field -> if count "low" field <= bit and bit <= count "high" field then Some field else None) (unwrap (J.items (unwrap (J.get "fields" layout)))) of
                    Some field -> Ok (J.JObj [("type", J.JStr (text "type" layout)), ("field", J.JStr (text "name" field)), ("bit", J.JNum (bit - count "low" field)), ("register", J.JStr name)])
                  | None -> Err "mapped register bit outside source field layout")))).

# Attribute the first and last hop of each path to a field of a bound register. `found` is
# the kept cells and `ends` each path's first and last node. Ok is (the two fields of each
# path, in order; the bindings as register -> type).
attribute found ends generated layoutText bindings =
  layouts = case J.parse layoutText of Ok doc -> (case J.items doc of Ok items -> items | Err _ -> []) | Err _ -> [];
  bound = List.fold (fn sofar binding -> case sofar of
      Err why -> Err why
    | Ok pairs -> (
        register = beforeFirst "=" binding;
        wantedType = case afterFirst "=" binding of Some name -> name | None -> "";
        case firstOf (fn layout -> if text "type" layout == wantedType then Some layout else None) (L.reverse layouts) of
            None -> Err "no layout for {binding}"
          | Some layout -> (if widthOf register generated < 0 or widthOf register generated + 1 != count "bits" layout then Err "generated register/layout width mismatch: {binding}"
                            else Ok (L.append (List.filter (fn pair -> case pair of (key, _) -> key != register) pairs) [(register, layout)])))) (Ok []) bindings;
  case bound of
      Err why -> Err why
    | Ok pairs -> (case List.fold (fn sofar pair -> case sofar of
          Err why -> Err why
        | Ok done -> (case pair of (first, last) -> (case (fieldOf pairs (Map.get (hopKey first) found), fieldOf pairs (Map.get (hopKey last) found)) of
              (Ok source, Ok destination) -> Ok ((source, destination) :: done)
            | (Err why, _) -> Err why
            | (_, Err why) -> Err why))) (Ok []) ends of
        Err why -> Err why
      | Ok done -> Ok (L.reverse done, List.map (fn pair -> case pair of (register, layout) -> (register, J.JStr (text "type" layout))) pairs)).

# Each path's first and last node.
endsOf paths = List.map (fn path -> case (L.head path.hops, L.last path.hops) of (Some first, Some last) -> (first.node, last.node) | _ -> ("", "")) paths.

contract = "Explicit ownership bindings; checked generated widths; not automatic ownership inference or equivalence proof.".

# The whole report. `ends` is the attribution of each path, or [] without attribution;
# `more` is what follows the figures: the input hashes, then the attribution's record.
reportJson analysis ends more =
  paths = List.map (fn pair -> case pair of (path, fields) -> (case (pathJson analysis.found path, fields) of
      (J.JObj entries, Some (source, destination)) -> J.JObj (L.append entries [("source_field", source), ("destination_field", destination)])
    | (plain, _) -> plain))
    (L.zip analysis.paths (case ends of [] -> List.map (fn _ -> None) analysis.paths | _ -> List.map (fn pair -> Some pair) ends));
  J.JObj (List.concat [analysis.head, [("detailed_setup_paths", J.JArr paths)], analysis.tail, more]).
