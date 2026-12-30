# Intent: what a preset build records, as a library for preset_manifest.sol and its tests:
# each preset's configuration, the source files a build depends on, the build id and ROM
# identity made from them, and the step that marks a finished build ready.
#
# An incomplete build never becomes loadable: `finish` repeats the timing gate, refuses a
# manifest from another preset or from changed sources, and refuses an empty artifact.
#
# The build id is the first 16 hex digits of the SHA-256 of the configuration and the input
# hashes written as Python's json.dumps(sort_keys=True) wrote them, so the id of a given
# source tree and configuration is what preset_manifest.py computed.
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Ord = use "std/order".

here = "boards/tangnano20k/sdram".

# --- configurations ---
shape compressed cpu ways lineBits placement = J.JObj [
  ("xlen", J.JNum 32), ("compressed", J.JBool compressed), ("cpu_mhz", J.JNum cpu), ("memory_mhz", J.JNum 48),
  ("ram_bytes", J.JNum 8388608), ("cache_bytes", J.JNum 65536), ("cache_ways", J.JNum ways),
  ("cache_line_bits", J.JNum lineBits), ("phase_degrees", J.JNum 135),
  ("placement", J.JNum placement), ("write_update", J.JBool True)].
# The options the split-clock presets add: what places the CPU with margin (see preset.sh)
# and the floorplan they route with.
tuned target config = List.fold (fn doc pair -> case pair of (key, value) -> J.set key value doc) config [
  ("placer_target_mhz", J.JNum target), ("map_option", J.JNum 3), ("route_option", J.JNum 1),
  ("route_maxfan", J.JNum 8), ("floorplan", J.JStr "fprisc-81.plan")].

config48 = shape True 48 1 12 2.
# The faster image: the CPU on its own clock behind the bridge. With the three-clock cache
# port it routes only with the floorplan, so it takes fprisc-81's plan and placement
# (docs/2026-11-06-THREE-CLOCK-PORT.md).
config72 = tuned 79 (shape True 72 2 11 3).
# The 81 MHz image: the RV32IM core since 2026-11-08 (docs/2026-11-08-IM-CANON.md), which
# closes 81 MHz at every placement option with the fprisc-81.plan floorplan; the IMC core
# closed only at placements 0 and 3 (docs/2026-11-06-THREE-CLOCK-PORT.md,
# docs/2026-11-08-IM-ONLY-BUILD.md).
config81 = tuned 89 (shape False 81 2 11 3).
# The fprisc-81 shape at 84 MHz, the highest clock the IM core closes at every placement
# option (docs/2026-11-08-FPRISC-84.md).
config84 = J.set "placer_target_mhz" (J.JNum 92) (J.set "cpu_mhz" (J.JNum 84) config81).
presets = [("fprisc-48", config48), ("fprisc-72", config72), ("fprisc-81", config81), ("fprisc-84", config84)].

# The preset SDRAM_PRESET names; fprisc-48 when it is unset or empty, for the older callers.
chosen setting = case setting of Ok name -> (if name == "" then "fprisc-48" else name) | Err _ -> "fprisc-48".
configOf name = case List.filter (fn pair -> case pair of (key, _) -> key == name) presets of
    (_, config) :: _ -> Ok config
  | [] -> Err "unknown SDRAM_PRESET: {name}".

whole key config = unwrap (J.num (unwrap (J.get key config))).
flag key config = case J.get key config of Ok value -> J.render value == "true" | Err _ -> False.

# --- inputs ---
named = ["cabal.project", "cabal.project.freeze", "simple-risc.cabal", "bin/Clash.hs",
  "boards/tangnano20k/tangnano20k.cst", "boards/tangnano20k/bootrom/bootrom.hex", "boards/tangnano20k/bootrom/bootrom-sdram.hex",
  "{here}/build.sh", "{here}/preset.sh", "{here}/preset_manifest.sol", "{here}/presets.sol",
  "{here}/floorplan_cst.py", "{here}/area_census.py", "{here}/path_census.py", "tools/PipelineLayout.hs",
  "{here}/io_timing.sol", "{here}/io_model.sol", "{here}/checks.sol", "{here}/io_timing_gw2ar18_qn88.json",
  "boards/tangnano20k/check_gowin_timing.sol"].

byName : List (String, a) -> List (String, a) .
byName pairs = L.sortWith (fn a b -> case a of (x, _) -> (case b of (y, _) -> if x < y then Ord.Less else if x == y then Ord.Equal else Ord.Greater)) pairs.
shaOf path = case readBytes path of Ok bytes -> Ok (Hex.encode (Sha256.bytes bytes)) | Err why -> Err "{path}: {why}".

# Every file a preset build depends on, by name, with its SHA-256: the core's sources
# (its sub-modules too, not only src/*.hs), the board RTL and floorplans here, and the
# named build files. Run from the repository root.
inputs _ =
  sources = String.lines (C.must ["find", "src", "-name", "*.hs", "-type", "f"] 0);
  board = String.lines (C.must ["find", here, "-maxdepth", "1", "-type", "f", "(", "-name", "*.v", "-o", "-name", "*.plan", ")"] 0);
  paths = List.fold (fn kept pair -> case pair of (path, _) -> (case kept of last :: _ -> (if last == path then kept else path :: kept) | [] -> [path])) []
    (byName (List.map (fn path -> (path, "")) (List.filter (fn path -> path != "") (List.concat [sources, board, named]))));
  List.fold (fn done path -> case done of
      Err why -> Err why
    | Ok hashed -> (case shaOf path of Ok hash -> Ok ((path, hash) :: hashed) | Err why -> Err why)) (Ok []) paths.

# --- identity ---
flat value = case value of J.JNum n -> "{n}" | J.JBool b -> C.truth b | J.JStr words -> C.text words | other -> J.render other.
sorted pairs = "\{{String.join ", " (List.map (fn pair -> case pair of (key, value) -> "{C.text key}: {value}") (byName pairs))}}".
buildId hashes config =
  settings = List.map (fn field -> case field of (key, value) -> (key, flat value)) (unwrap (J.fields config));
  String.slice (C.digest "\{\"configuration\": {sorted settings}, \"inputs\": {sorted (List.map (fn pair -> case pair of (path, hash) -> (path, C.text hash)) hashes)}}") 0 16.

romIdentity hashes config = J.JObj [
  ("protocol", J.JStr "SRID1"), ("isa", J.JStr (if flag "compressed" config then "rv32imc" else "rv32im")),
  ("cpu_mhz", J.JNum (whole "cpu_mhz" config)), ("mem_mhz", J.JNum (whole "memory_mhz" config)),
  ("ram_bytes", J.JNum (whole "ram_bytes" config)), ("max_bytes", J.JNum 2097152),
  ("capabilities", J.JStr "PMXQVHTUICG"), ("build_id", J.JStr (buildId hashes config))].

# --- finishing a build ---
artifacts = ["impl/pnr/sdram_test.fs", "impl/pnr/sdram_test.tr", "pipeline_top.v", "pll.v", "clocks.sdc", "build.tcl", "pins.cst"].

# The timing gate for a configuration: both clocks when the memory has its own.
gateCommand config timing = List.concat [
  ["sol", "boards/tangnano20k/check_gowin_timing.sol", timing, "--freq-mhz", "{whole "cpu_mhz" config}"],
  if whole "memory_mhz" config != whole "cpu_mhz" config then ["--memory-freq-mhz", "{whole "memory_mhz" config}"] else []].

hashAll out = List.fold (fn done name -> case done of
    Err why -> Err why
  | Ok hashed -> (if (case C.run ["test", "-s", "{out}/{name}"] 0 of (code, _, _) -> code != 0) then Err "empty build artifact: {out}/{name}"
                  else (case shaOf "{out}/{name}" of Ok hash -> Ok ((name, J.JStr hash) :: hashed) | Err why -> Err why))) (Ok []) artifacts.

# Mark the build in `out` ready, or say why not. `current` gives the inputs as they are now
# and `gate` runs the timing gate (a command line to an exit status); the tests give their
# own. The manifest is rewritten only on success, so a refusal leaves it not ready.
finishIn out name rtl current gate =
  manifest = "{out}/build-manifest.json";
  case (configOf name, J.parse (C.must ["cat", manifest] 0)) of
      (Err why, _) -> Err why
    | (_, Err why) -> Err "{manifest}: {why}"
    | (Ok config, Ok report) -> (
        recorded = case J.get "preset" report of Ok value -> (case J.text value of Ok words -> words | Err _ -> J.render value) | Err _ -> name;
        was = case J.get "inputs" report of Ok value -> (case J.fields value of Ok fields -> Ok (byName (List.map (fn f -> case f of (path, hash) -> (path, J.render hash)) fields)) | Err why -> Err why) | Err why -> Err why;
        if recorded != name then Err "manifest records {recorded}, not {name}"
        else (case (was, current Unit) of
            (Err why, _) -> Err "{manifest}: {why}"
          | (_, Err why) -> Err why
          | (Ok before, Ok now) ->
              if before != byName (List.map (fn pair -> case pair of (path, hash) -> (path, C.text hash)) now) then Err "preset inputs changed during build; rebuild before loading"
              # Repeat the gate here so that running this step alone cannot mark a failed
              # placement ready. Hash the checked report and the final bitstream.
              else if gate (gateCommand config "{out}/impl/pnr/sdram_test.tr") != 0 then Err "the timing gate refused {out}/impl/pnr/sdram_test.tr"
              else (case (hashAll out, shaOf rtl) of
                  (Err why, _) -> Err why
                | (_, Err why) -> Err why
                | (Ok hashed, Ok rtlHash) -> (
                    identified = case J.get "rom_identity" report of Ok _ -> report | Err _ -> J.set "rom_identity" (romIdentity now config) report;
                    done = J.set "rtl" (J.JObj [("path", J.JStr (C.resolved rtl)), ("sha256", J.JStr rtlHash)])
                      (J.set "artifacts" (J.JObj (L.reverse hashed)) (J.set "ready" (J.JBool True) identified));
                    _ = writeNow manifest (C.pyJson 0 done + "\n");
                    Ok Unit)))).
