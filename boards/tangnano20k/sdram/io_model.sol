# Intent: the sourced SDRAM I/O model, as a library for io_timing.sol and check_io_timing.sol:
# the audit of a profile of datasheet and board bounds, and the bounded SDC it supports.
#
# An unknown bound is never replaced by zero or by the opposite bound. A complete model
# supplies constraints; it is not routed I/O or protocol signoff.
#
# Numbers are written as Python's json.dumps and '{:.9f}' wrote them (checks.sol), and a sum
# of whole numbers stays a whole number, so a model file reads the same as before the port.
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".

device = "GW2AR-LV18QN88C8/I7".
parameters = ["t_ac_max", "t_oh_min", "t_cmd_setup", "t_cmd_hold", "t_data_setup", "t_data_hold", "t_dqm_setup", "t_dqm_hold",
  "clock_flight_min", "clock_flight_max", "read_flight_min", "read_flight_max", "command_flight_min", "command_flight_max",
  "write_flight_min", "write_flight_max", "dqm_flight_min", "dqm_flight_max", "setup_uncertainty", "hold_uncertainty"].

# --- JSON values ---
member name doc = case J.get name doc of Ok value -> Some value | Err _ -> None.
isNull value = J.render value == "null".
isObject value = case J.fields value of Ok _ -> True | Err _ -> False.
textOf value = case value of Some v -> (case J.text v of Ok t -> Some t | Err _ -> None) | None -> None.
hasText value = case textOf value of Some t -> String.trim t != "" | None -> False.
plainWhole text = not (String.contains "." text or String.contains "e" text or String.contains "E" text).

finite : F64 -> Bool .
finite x = x == x and x - x == 0.0.

# A JSON number that is finite and not negative, as (whole, value); anything else is None.
amount : J.Json -> Option (Bool, F64) .
amount value = case J.num value of
    Ok n -> if n >= 0 then Some (True, F64.ofInt n) else None
  | Err _ -> (case J.real value of
        Ok text -> (case Try.parseF64 text of
            Ok x -> if finite x and x >= 0.0 then Some (plainWhole text, x) else None
          | Err _ -> None)
      | Err _ -> None).
amountOf value = case value of Some v -> amount v | None -> None.
known value = case value of Some _ -> True | None -> False.

# A number as json.dumps writes it: a whole one without a fraction, the rest as repr.
numberText : (Bool, F64) -> String .
numberText pair = case pair of (whole, x) -> if whole then "{Num.round x}" else C.real x.

# Any JSON value laid out as json.dumps(indent=2) does, opening at `depth`.
pyJson : Int -> (value : J.Json | measure value) -> String .
pyJson depth value = case value of
    J.JNull -> "null"
  | J.JBool b -> (if b then "true" else "false")
  | J.JNum n -> "{n}"
  | J.JReal text -> (if plainWhole text then (if text == "-0" then "0" else text)
                     else (case Try.parseF64 text of Ok x -> C.real x | Err _ -> text))
  | J.JStr text -> C.text text
  | J.JArr items -> C.array depth (L.reverse (pyItems (depth + 1) items []))
  | J.JObj fields -> (if fields == [] then "\{}" else "\{\n{String.join ",\n" (L.reverse (pyFields (depth + 1) fields []))}\n{C.pad depth}}").
pyItems : Int -> (items : List J.Json | measure items) -> List String -> List String .
pyItems depth items done = case items of [] -> done | item :: rest -> pyItems depth rest (pyJson depth item :: done).
pyFields : Int -> (fields : List (String, J.Json) | measure fields) -> List String -> List String .
pyFields depth fields done = case fields of [] -> done | (name, inner) :: rest -> pyFields depth rest ("{C.pad depth}{C.text name}: {pyJson depth inner}" :: done).

# --- the controller's constant ports ---
# CKE and CS_n are constants in sdram.v and so are not timed outputs; if either stops being
# the documented constant, the I/O coverage has to be revisited.
assigns port bit source = List.any (fn line -> case String.words line of
      "assign" :: rest -> String.startsWith "{port}=1'b{bit};" (String.join "" rest)
    | _ -> False) (String.lines source).
checkStaticPorts source =
  if not (assigns "SDRAM_CKE" 1 source) then Err "SDRAM_CKE is no longer the documented constant; update I/O coverage"
  else if not (assigns "SDRAM_nCS" 0 source) then Err "SDRAM_nCS is no longer the documented constant; update I/O coverage"
  else Ok Unit.

# --- the audit ---
shortText : F64 -> String .
shortText x = if F64.ofInt (Num.round x) == x then "{Num.round x}" else C.real x.

first results = case List.filter (fn r -> r != "") results of [] -> "" | why :: _ -> why.
valueOf name values = case List.filter (fn pair -> case pair of (key, _) -> key == name) values of
    (_, v) :: _ -> Some v
  | [] -> None.
real : Option (Bool, F64) -> F64 .
real value = case value of Some (_, x) -> x | None -> 0.0.

# What one parameter entry says: ("", Some value) when verified and sourced, ("", None) when
# it is missing, or (why, None) when it is malformed.
entry key item =
  if not (isObject item) then ("{key}: expected ns/status/source object", None)
  else (ns = member "ns" item;
        absent = case ns of Some v -> isNull v | None -> True;
        value = amountOf ns;
        if not absent and not (known value) then ("{key}: ns must be finite, nonnegative, or null", None)
        else if absent or textOf (member "status" item) != Some "verified" or not (hasText (member "source" item)) then ("", None)
        else ("", value)).

# A sum of bounds, each added or taken away; whole when every one is.
total : List (Bool, Option (Bool, F64)) -> (Bool, F64) .
total terms = List.fold (fn sum term -> case sum of (whole, x) -> (case term of
      (add, Some (w, v)) -> (whole and w, if add then x + v else x - v)
    | (_, None) -> (whole, x))) (case terms of (_, Some (w, v)) :: _ -> (w, v) | _ -> (True, 0.0)) (List.drop 1 terms).

# Audit a parsed profile for one memory clock, phase and burst length. Ok is the model:
#   { missing, complete, freq, phase, burst, period, edge, delays, profile }
# `delays` is [(group, min, max)] for read, command, write and dqm when the model is
# complete, else []. Err is a profile or request that is wrong, not merely incomplete.
audit : J.Json -> F64 -> F64 -> Int -> Result { missing : List String, complete : Bool, freq : F64, phase : F64, burst : Int, period : F64, edge : F64, delays : List (String, (Bool, F64), (Bool, F64)), profile : J.Json } String .
audit profile freq phase burst =
  table = case member "parameters_ns" profile of Some t -> t | None -> J.JObj [];
  names = case J.fields table of Ok fields -> List.map (fn f -> case f of (name, _) -> name) fields | Err _ -> [];
  entries = List.map (fn key -> case member key table of Some item -> (key, entry key item) | None -> (key, ("", None))) parameters;
  values = L.concatMap (fn e -> case e of (key, (_, Some v)) -> [(key, v)] | _ -> []) entries;
  v = fn key -> valueOf key values;
  has = fn key -> known (v key);
  qualification = case member "qualification" profile of Some q -> q | None -> J.JObj [];
  low = amountOf (member "min_mhz" qualification);
  high = amountOf (member "max_mhz" qualification);
  rangeOk = known low and known high and real high != 0.0 and real low <= real high;
  missing = List.concat [
    L.concatMap (fn e -> case e of (key, (_, None)) -> [key] | _ -> []) entries,
    L.concatMap (fn key -> if hasText (member key qualification) then [] else ["qualification.{key}"]) ["source", "operating_conditions", "boundary_accounting"],
    if textOf (member "status" qualification) == Some "verified" then [] else ["qualification.status"],
    if (case member "cas_latency" qualification of Some c -> J.render c == "2" and J.num c == Ok 2 | None -> False)
       and (case member "burst_words" qualification of Some b -> J.num b == Ok burst | None -> False) then [] else ["qualification.cas2_burst{burst}"],
    if rangeOk then [] else ["qualification.frequency_range"]];
  period = 1000.0 / freq;
  edge = period * phase / 360.0;
  outward = fn name prefix flight -> (name,
    total [(True, v "{flight}_flight_min"), (False, v "clock_flight_max"), (False, v "t_{prefix}_hold")],
    total [(True, v "{flight}_flight_max"), (False, v "clock_flight_min"), (True, v "t_{prefix}_setup")]);
  wrong = first [
    if not (finite freq) or freq <= 0.0 then "memory frequency must be finite and positive" else "",
    if not (finite phase) or phase < 0.0 or phase >= 360.0 then "phase must be finite and in [0, 360) degrees" else "",
    if not (isObject profile) or (case member "schema_version" profile of Some s -> J.render s != "1" | None -> True)
       or textOf (member "device" profile) != Some device then "profile must use schema 1 for {device}" else "",
    if textOf (member "reference_plane" profile) != Some "fpga_sdram_io_boundary" then "profile must specify the FPGA SDRAM I/O boundary" else "",
    if not (isObject table) or List.any (fn key -> not (List.any (fn n -> n == key) names)) parameters
       or List.any (fn n -> not (List.any (fn key -> n == key) parameters)) names then "parameter names differ from the required I/O model" else "",
    first (List.map (fn e -> case e of (_, (why, _)) -> why) entries),
    first (List.map (fn group -> if has "{group}_flight_min" and has "{group}_flight_max" and real (v "{group}_flight_min") > real (v "{group}_flight_max")
      then "{group} flight minimum exceeds maximum" else "") ["clock", "read", "command", "write", "dqm"]),
    if has "t_ac_max" and real (v "t_ac_max") == 0.0 then "t_ac_max must be positive" else "",
    if has "t_ac_max" and has "t_oh_min" and real (v "t_oh_min") > real (v "t_ac_max") then "read hold minimum exceeds read access maximum" else "",
    if not (isObject qualification) then "qualification must be an object" else "",
    if rangeOk and not (real low <= freq and freq <= real high) then "{shortText freq} MHz is outside qualified [{shortText (real low)}, {shortText (real high)}] MHz" else ""];
  if wrong != "" then Err wrong
  else Ok { missing = missing, complete = missing == [], freq = freq, phase = phase, burst = burst, period = period, edge = edge,
            delays = if missing != [] then [] else [
              ("read", total [(True, v "clock_flight_min"), (True, v "t_oh_min"), (True, v "read_flight_min")],
                       total [(True, v "clock_flight_max"), (True, v "t_ac_max"), (True, v "read_flight_max")]),
              outward "command" "cmd" "command", outward "write" "data" "write", outward "dqm" "dqm" "dqm"],
            profile = profile }.

# The model as the fields of its JSON file, in order; io_timing.sol adds the file hashes.
modelFields model = List.concat [[
  ("schema_version", "1"), ("device", C.text device), ("model_complete", C.truth model.complete),
  ("missing", C.array 1 (List.map C.text model.missing)),
  ("memory_mhz", C.real model.freq), ("phase_degrees", C.real model.phase), ("cas_latency", "2"), ("burst_words", "{model.burst}"),
  ("period_ns", C.real model.period), ("nominal_launch_to_memory_edge_ns", C.real model.edge),
  ("nominal_memory_edge_to_next_capture_ns", C.real (model.period - model.edge)),
  ("signoff", "false"),
  ("scope", C.text "Static I/O bounds only; routed path coverage, clock propagation, pulse widths, bus turnaround and SDRAM protocol remain to be checked."),
  ("static_ports", C.object 1 [("O_sdram_cs_n", "0"), ("O_sdram_cke", "1")]),
  ("profile", pyJson 1 model.profile)],
  if not model.complete then [] else [("delays_ns", C.object 1 (List.map (fn d -> case d of (name, low, high) ->
    (name, C.object 2 [("min", numberText low), ("max", numberText high)])) model.delays))]].

uncertaintyOf : J.Json -> String -> F64 .
uncertaintyOf table check = case member "{check}_uncertainty" table of Some item -> real (amountOf (member "ns" item)) | None -> 0.0.
delayOf : List (String, (Bool, F64), (Bool, F64)) -> String -> String -> F64 .
delayOf delays group pick = case List.filter (fn d -> case d of (name, _, _) -> name == group) delays of
    (_, (_, low), (_, high)) :: _ -> if pick == "min" then low else high
  | [] -> 0.0.

# The bounded SDC of a complete model. `split` is a memory clock of its own (clk_memory)
# instead of the core's.
renderSdc model split =
  source = if split then "pll/memory/pll/CLKOUTP" else "pll/pll_s2/CLKOUTP";
  memoryClock = if split then "clk_memory" else "clk_core";
  table = case member "parameters_ns" model.profile of Some t -> t | None -> J.JObj [];
  if not model.complete then Err "cannot emit SDC with missing or unverified bounds"
  else Ok (String.join "\n" (List.concat [[
    "# Bounded SDRAM I/O model. This file does not establish routed I/O signoff.",
    "# Source clock already contains the SDRAM phase; do not apply it twice.",
    "# Gowin propagates clk_sdram onto the output net; the named alias needs -add.",
    "create_generated_clock -name sdram_io_clk -source [get_pins \{{source}}] -master_clock clk_sdram -divide_by 1 -add [get_ports \{O_sdram_clk}]"],
    L.concatMap (fn ends -> case ends of (start, end) -> List.map (fn check ->
      "set_clock_uncertainty -{check} {C.fixed9 (uncertaintyOf table check)} -from [get_clocks \{{start}}] -to [get_clocks \{{end}}]") ["setup", "hold"])
      [(memoryClock, "sdram_io_clk"), ("sdram_io_clk", memoryClock)],
    L.concatMap (fn g -> case g of (direction, group, ports) -> List.map (fn bound ->
      "set_{direction}_delay -clock sdram_io_clk -{bound} {C.fixed9 (delayOf model.delays group bound)} [get_ports \{{ports}}]") ["min", "max"])
      [("input", "read", "IO_sdram_dq[*]"), ("output", "write", "IO_sdram_dq[*]"),
       ("output", "command", "O_sdram_addr[*] O_sdram_ba[*] O_sdram_ras_n O_sdram_cas_n O_sdram_wen_n"), ("output", "dqm", "O_sdram_dqm[*]")],
    ["# CKE=1 and CS_n=0 are constant in this controller, not timed outputs."]]) + "\n").
