# Intent: tests of the preset manifest (presets.sol, preset_manifest.sol) and of what
# preset.sh pins, without a build. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/test_preset_manifest.sol
#
# What each test catches is in its name. The build ids compared with constants are the ones
# preset_manifest.py computed for the same inputs: a change to the id's formula would make
# every recorded manifest and flashed ROM identity disagree with a rebuild of the same source.
P = use "presets".
C = use "checks".
J = use "std/jsondoc".
Test = use "std/test".
L = use "std/list".

here = "boards/tangnano20k/sdram".
scratch = "output/tangnano20k/preset-manifest-tests".

# --- preset.sh, sourced with only the given SDRAM_ settings ---
names = "SDRAM_CPU_FREQ_MHZ SDRAM_FREQ_MHZ SDRAM_CACHE_WAYS SDRAM_CACHE_LINE_BITS SDRAM_PLACE_OPTION SDRAM_TARGET_MHZ SDRAM_MAP_OPTION SDRAM_ROUTE_OPTION SDRAM_ROUTE_MAXFAN".
sourced settings after = C.apart settings ["bash", "-c", "source \"$1\"; {after}", "bash", "{here}/preset.sh"].
settingsOf settings = sourced settings "for n in {names}; do printf \"%s=%s\\n\" \"$n\" \"$\{!n:-}\"; done".
refusal settings message = case sourced settings "" of (status, _, err) -> status != 0 and String.contains message err.
shows settings after = case sourced settings after of (status, out, _) -> if status == 0 then out else "exit {status}".

# --- the manifest script, and stand-in build folders ---
fresh name = _ = C.must ["rm", "-rf", "{scratch}/{name}"] 0; _ = C.folder "{scratch}/{name}/impl/pnr"; "{scratch}/{name}".
slurp path = C.must ["cat", path] 0.
ready folder = case J.parse (slurp "{folder}/build-manifest.json") of Ok doc -> (case J.get "ready" doc of Ok value -> J.render value | Err _ -> "absent") | Err why -> why.
identity key hashes config = J.render (unwrap (J.get key (P.romIdentity hashes config))).
setting key config = J.render (unwrap (J.get key config)).
# Test.equal names what was wanted first; here what was found comes first.
same name found wanted = Test.equal name wanted found.
within path doc = case J.path path doc of Ok value -> J.render value | Err _ -> "absent".
script settings arguments = C.apart settings (List.concat [["sol", "{here}/preset_manifest.sol"], arguments]).

>! inputsA = [("src/SimpleRisc.hs", "1111"), ("boards/tangnano20k/bootrom/bootrom-sdram.hex", "2222")];
   inputsB = [("src/SimpleRisc.hs", "1111"), ("boards/tangnano20k/bootrom/bootrom-sdram.hex", "3333")];
   one = [("src/SimpleRisc.hs", "1111")];

   # A begin that cannot collect its inputs (here: no tool can be found) after an earlier success.
   broken = fresh "broken-begin";
   _ = writeNow "{broken}/build-manifest.json" "\{\"ready\": true}";
   sol = String.trim (C.must ["sh", "-c", "command -v sol"] 0);
   brokenStatus = case C.run ["env", "PATH=/nonexistent", "SDRAM_PRESET=fprisc-48", sol, "{here}/preset_manifest.sol", "begin", broken] 0 of (status, _, _) -> status;

   changed = fresh "changed-source";
   _ = writeNow "{changed}/build-manifest.json" "\{\"ready\": false, \"inputs\": \{\"core\": \"before\"}}";
   changedRun = script [] ["finish", changed, "unused.v"];

   other = fresh "other-preset";
   _ = writeNow "{other}/build-manifest.json" "\{\"preset\": \"fprisc-48\", \"ready\": false, \"inputs\": \{}}";
   otherRun = script [("SDRAM_PRESET", "fprisc-72")] ["finish", other, "unused.v"];

   # A complete stand-in build of fprisc-72; the gate stands in for the timing check and
   # passes only the command line that names both of the preset's clocks.
   built = fresh "finish-72";
   _ = writeNow "{built}/build-manifest.json" "\{\"preset\": \"fprisc-72\", \"ready\": false, \"inputs\": \{\"src/SimpleRisc.hs\": \"1111\"}}";
   _ = List.map (fn name -> writeNow "{built}/{name}" "x") (List.concat [P.artifacts, ["rtl.v"]]);
   bothClocks = fn argv -> if List.drop (List.len argv - 4) argv == ["--freq-mhz", "72", "--memory-freq-mhz", "48"] then 0 else 1;
   finished = P.finishIn built "fprisc-72" "{built}/rtl.v" (fn _ -> Ok one) bothClocks;
   finishedDoc = unwrap (J.parse (slurp "{built}/build-manifest.json"));

   # The same build with one artifact empty, and with a gate that refuses.
   hollow = fresh "empty-artifact";
   _ = writeNow "{hollow}/build-manifest.json" "\{\"preset\": \"fprisc-72\", \"ready\": false, \"inputs\": \{\"src/SimpleRisc.hs\": \"1111\"}}";
   _ = List.map (fn name -> writeNow "{hollow}/{name}" (if name == "pll.v" then "" else "x")) (List.concat [P.artifacts, ["rtl.v"]]);
   hollowRun = P.finishIn hollow "fprisc-72" "{hollow}/rtl.v" (fn _ -> Ok one) (fn _ -> 0);
   _ = writeNow "{hollow}/pll.v" "x";
   gatedRun = P.finishIn hollow "fprisc-72" "{hollow}/rtl.v" (fn _ -> Ok one) (fn _ -> 1);

   real = case P.inputs Unit of Ok hashed -> List.map (fn pair -> case pair of (path, _) -> path) hashed | Err why -> [why];
   Script.exit (Test.run [
     same "begin: a begin that fails still leaves an earlier success not ready" (brokenStatus != 0, ready broken) (True, "false"),
     Test.that "finish: sources changed since begin are refused, and the manifest stays not ready"
       (case changedRun of (status, _, err) -> status != 0 and String.contains "inputs changed" err and ready changed == "false"),
     Test.that "finish: a manifest begun under another preset is refused"
       (case otherRun of (status, _, err) -> status != 0 and String.contains "records fprisc-48" err),
     same "finish: fprisc-72 runs the gate with both its clocks, then is ready with its identity"
       (finished, within ["ready"] finishedDoc, within ["rom_identity", "cpu_mhz"] finishedDoc) (Ok Unit, "true", "72"),
     same "finish: an empty artifact is refused and the manifest stays not ready" (hollowRun, ready hollow) (Err "empty build artifact: {hollow}/pll.v", "false"),
     Test.that "finish: a refusing timing gate leaves the manifest not ready" (gatedRun != Ok Unit and ready hollow == "false"),
     same "gate: one clock when the memory shares the CPU's" (List.drop 3 (P.gateCommand P.config48 "t.tr")) ["--freq-mhz", "48"],

     same "identity: the same inputs in another order give the same identity" (P.romIdentity inputsA P.config48) (P.romIdentity (L.reverse inputsA) P.config48),
     same "identity: every field of fprisc-48's"
       (List.map (fn key -> identity key inputsA P.config48) ["protocol", "isa", "cpu_mhz", "mem_mhz", "ram_bytes", "max_bytes", "capabilities"])
       ["\"SRID1\"", "\"rv32imc\"", "48", "48", "8388608", "2097152", "\"PMXQVHTUICG\""],
     same "identity: the build id is the one preset_manifest.py gave these inputs, for each preset"
       (List.map (fn pair -> case pair of (_, settings) -> P.buildId inputsA settings) P.presets)
       ["c4c01a848741f951", "797fdfa0394b2948", "489014739e09ce6b", "ac74d89db38751ab"],
     same "identity: a name that is not ASCII is hashed as json.dumps escaped it" (P.buildId [("é", "x")] P.config84) "e62bfc82335ea167",
     Test.that "identity: another ROM image gives another build id" (P.buildId inputsA P.config48 != P.buildId inputsB P.config48),
     Test.that "identity: fprisc-72 has its clocks and its own build id"
       (identity "cpu_mhz" one P.config72 == "72" and identity "mem_mhz" one P.config72 == "48" and P.buildId one P.config72 != P.buildId one P.config48),
     same "identity: the IM presets say rv32im" (identity "isa" one P.config81, identity "isa" one P.config84, identity "cpu_mhz" one P.config84) ("\"rv32im\"", "\"rv32im\"", "84"),

     same "presets: fprisc-48 keeps the validated one-way geometry" (setting "cache_ways" P.config48, setting "cache_line_bits" P.config48) ("1", "12"),
     same "presets: fprisc-72's clocks, geometry, placement and floorplan"
       (List.map (fn key -> setting key P.config72) ["cpu_mhz", "memory_mhz", "cache_ways", "cache_line_bits", "placement", "placer_target_mhz", "floorplan"])
       ["72", "48", "2", "11", "3", "79", "\"fprisc-81.plan\""],
     same "presets: fprisc-81's placement, floorplan and core" (setting "placement" P.config81, setting "floorplan" P.config81, setting "compressed" P.config81) ("3", "\"fprisc-81.plan\"", "false"),
     same "presets: fprisc-84 is fprisc-81 with only the clock and the placer target changed"
       (setting "cpu_mhz" P.config84, setting "placer_target_mhz" P.config84, J.set "placer_target_mhz" (J.JNum 89) (J.set "cpu_mhz" (J.JNum 81) P.config84)) ("84", "92", P.config81),
     same "presets: an unknown name is refused, an unset one is fprisc-48" (P.configOf "fprisc-99", P.chosen (Err "unset"), P.chosen (Ok "")) (Err "unknown SDRAM_PRESET: fprisc-99", "fprisc-48", "fprisc-48"),
     Test.that "presets: the script refuses an unknown name" (case script [("SDRAM_PRESET", "fprisc-99")] ["begin", "{scratch}/unknown"] of (status, _, err) -> status == 1 and String.contains "unknown SDRAM_PRESET" err),

     Test.that "inputs: the floorplan, the core's sub-modules and this script's own sources are hashed"
       (List.all (fn path -> List.any (fn found -> found == path) real)
         ["{here}/fprisc-81.plan", "src/SimpleRisc/Types.hs", "{here}/preset_manifest.sol", "{here}/presets.sol", "{here}/io_timing.sol"]),
     Test.that "inputs: fprisc-81's floorplan exists" (case C.run ["test", "-f", "{here}/fprisc-81.plan"] 0 of (status, _, _) -> status == 0),

     same "preset.sh: fprisc-48 pins the one-way geometry" (shows [("SDRAM_PRESET", "fprisc-48")] "printf \"%s %s\\n\" \"$SDRAM_CACHE_WAYS\" \"$SDRAM_CACHE_LINE_BITS\"") "1 12\n",
     Test.that "preset.sh: fprisc-48 refuses two ways" (refusal [("SDRAM_PRESET", "fprisc-48"), ("SDRAM_CACHE_WAYS", "2")] "requires SDRAM_CACHE_WAYS=1"),
     Test.that "preset.sh: fprisc-48 refuses a diagnostic ROM" (refusal [("SDRAM_PRESET", "fprisc-48"), ("SDRAM_ROM_FILE", "/tmp/diagnostic.hex")] "SDRAM_ROM_FILE is incompatible"),
     Test.that "preset.sh: fprisc-48 refuses build options" (refusal [("SDRAM_PRESET", "fprisc-48"), ("SDRAM_ROUTE_MAXFAN", "8")] "SDRAM_ROUTE_MAXFAN is incompatible"),
     same "preset.sh: fprisc-72 pins its clocks, geometry and options" (case settingsOf [("SDRAM_PRESET", "fprisc-72")] of (status, out, _) -> (status, String.lines out))
       (0, ["SDRAM_CPU_FREQ_MHZ=72", "SDRAM_FREQ_MHZ=48", "SDRAM_CACHE_WAYS=2", "SDRAM_CACHE_LINE_BITS=11", "SDRAM_PLACE_OPTION=3",
            "SDRAM_TARGET_MHZ=79", "SDRAM_MAP_OPTION=3", "SDRAM_ROUTE_OPTION=1", "SDRAM_ROUTE_MAXFAN=8"]),
     Test.that "preset.sh: fprisc-72 refuses another clock, another geometry and what-if constraints"
       (List.all (fn case3 -> case case3 of (name, value, message) -> refusal [("SDRAM_PRESET", "fprisc-72"), (name, value)] message)
         [("SDRAM_CPU_FREQ_MHZ", "96", "requires SDRAM_CPU_FREQ_MHZ=72"), ("SDRAM_CACHE_WAYS", "1", "requires SDRAM_CACHE_WAYS=2"), ("SDRAM_EXTRA_SDC", "/tmp/cut.sdc", "SDRAM_EXTRA_SDC is incompatible")]),
     Test.that "preset.sh: an unknown preset is refused" (refusal [("SDRAM_PRESET", "fprisc-99")] "unknown SDRAM_PRESET"),
     same "preset.sh: fprisc-81 pins its clock, placement, floorplan and the IM core"
       (shows [("SDRAM_PRESET", "fprisc-81")] "printf \"%s %s %s %s\" \"$SDRAM_CPU_FREQ_MHZ\" \"$SDRAM_PLACE_OPTION\" \"$SDRAM_FLOORPLAN\" \"$SDRAM_RVC\"") "81 3 {here}/fprisc-81.plan 0",
     Test.that "preset.sh: the compressed presets refuse the IM core"
       (List.all (fn name -> refusal [("SDRAM_PRESET", name), ("SDRAM_RVC", "0")] "requires SDRAM_RVC=1") ["fprisc-48", "fprisc-72"]),
     same "preset.sh: fprisc-84 is the 81 shape at 84"
       (shows [("SDRAM_PRESET", "fprisc-84")] "printf \"%s %s %s\" \"$SDRAM_CPU_FREQ_MHZ\" \"$SDRAM_TARGET_MHZ\" \"$SDRAM_PLACE_OPTION\"") "84 92 3",
     Test.that "preset.sh: only the split-clock presets take a floorplan, and only their own"
       (refusal [("SDRAM_PRESET", "fprisc-48"), ("SDRAM_FLOORPLAN", "{here}/fprisc-81.plan")] "SDRAM_FLOORPLAN is incompatible"
        and List.all (fn name -> refusal [("SDRAM_PRESET", name), ("SDRAM_FLOORPLAN", "other.plan")] "requires SDRAM_FLOORPLAN=") ["fprisc-72", "fprisc-81", "fprisc-84"])]).
