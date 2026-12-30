# Intent: check the SDRAM I/O model without hardware: its bound arithmetic, what it refuses,
# and that build.sh consults it before anything expensive. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_io_timing.sol
#
# The complete profile used here contains artificial test values, never chip specifications.
#
# What each case catches:
#   independent-arithmetic-and-sdc   a delay computed from the wrong bounds or signs, or an SDC
#                                    with a line missing, a phase applied twice, or the wrong PLL pin
#   missing-<parameter>              a bound that is absent treated as known (zero, or the opposite bound)
#   invalid-number-<value>           a negative, boolean, non-finite or textual bound accepted
#   invalid-profile-shapes           a profile of the wrong shape audited instead of refused
#   scope-provenance-ranges          a frequency outside the qualified range, crossed bounds, or a
#                                    bound without a verified source counted as complete
#   static-port-coverage-contract    CKE or CS_n no longer constant in sdram.v while still untimed
#   timing-guard-nonfinite-frequency the timing check accepting nan or inf as a clock
#   cli-refusals-no-stale-sdc        constraints of an older run left behind after a refusal, or the
#                                    profile overwritten by the output
#   build-preflight-...              build.sh reaching for the RTL before the model refused, or not
#                                    carrying the bounded constraints into clocks.sdc
#   single-and-split-pll-...         the PLL phase setting, the SDC phase and the model disagreeing,
#                                    or a phase off the 22.5-degree steps accepted
# Results go to output/tangnano20k/sdram-io-model-tests/results.json, written as incomplete
# first, so a failed run leaves no earlier pass standing.
M = use "io_model".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".

here = "boards/tangnano20k/sdram".
out = "output/tangnano20k/sdram-io-model-tests".

# --- building profiles ---
setIn : (path : List String | measure path) -> J.Json -> J.Json -> J.Json .
setIn path value doc = case path of
    [] -> value
  | key :: rest -> J.set key (setIn rest value (case J.get key doc of Ok inner -> inner | Err _ -> J.JObj [])) doc.

artificial = J.JStr "ARTIFICIAL UNIT TEST ONLY".
bounds = [J.JReal "5.4", J.JReal "2.5", J.JReal "1.5", J.JReal "0.8", J.JNum 2, J.JNum 1, J.JReal "1.2", J.JReal "0.6", J.JReal "0.1", J.JReal "0.3",
          J.JReal "0.2", J.JReal "0.4", J.JReal "0.2", J.JReal "0.7", J.JReal "0.4", J.JReal "0.9", J.JReal "0.3", J.JReal "0.8", J.JReal "0.25", J.JReal "0.1"].
fixture base =
  qualified = List.fold (fn doc pair -> case pair of (key, value) -> setIn ["qualification", key] value doc) base [
    ("status", J.JStr "verified"), ("source", artificial), ("operating_conditions", J.JStr "Not a memory specification"),
    ("boundary_accounting", J.JStr "Synthetic boundary"), ("min_mhz", J.JNum 48), ("max_mhz", J.JNum 66)];
  List.fold (fn doc pair -> case pair of (key, value) ->
    setIn ["parameters_ns", key] (J.JObj [("ns", value), ("status", J.JStr "verified"), ("source", artificial)]) doc) qualified (List.zip M.parameters bounds).
bound key value profile = setIn ["parameters_ns", key, "ns"] value profile.

# --- judging audits ---
audit profile = M.audit profile 54.0 135.0 4.
refused result = case result of Err _ -> True | Ok _ -> False.
incomplete result = case result of Ok model -> not model.complete | Err _ -> False.
near : F64 -> F64 -> F64 -> Bool .
near x want slack = x - want < slack and want - x < slack.
delaysAre : List (String, (Bool, F64), (Bool, F64)) -> String -> F64 -> F64 -> Bool .
delaysAre delays group low high = List.any (fn d -> case d of (name, (_, a), (_, b)) -> name == group and near a low 0.000000001 and near b high 0.000000001) delays.
edges : F64 -> F64 -> Bool .
edges period edge = near edge 6.944444444 0.00000001 and near (period - edge) 11.574074074 0.00000001.

# --- running things ---
status argv = case C.run argv 0 of (code, _, _) -> code.
slurp path = C.must ["cat", path] 0.
present path = status ["test", "-e", path] == 0.
field name path = case J.parse (slurp path) of Ok doc -> (case J.get name doc of Ok value -> J.render value | Err _ -> "absent") | Err why -> why.

# build.sh with only these SDRAM_ settings in its environment: (status, output, errors).
build settings mode = C.run (List.concat [
  ["sh", "-c", "for v in $(env | sed -n 's/^\\(SDRAM_[A-Za-z0-9_]*\\)=.*/\\1/p'); do unset $v; done; exec env \"$@\"", "sh"],
  List.map (fn pair -> case pair of (name, value) -> "{name}={value}") settings,
  ["bash", "{here}/build.sh", mode]]) 0.

phaseCase pair = case pair of (phase, bits) -> List.all (fn modeCpu -> case modeCpu of (mode, cpu) ->
  (folder = "{out}/phase-{mode}-{phase}";
   case build [("SDRAM_FREQ_MHZ", "54"), ("SDRAM_GENERATE_ONLY", "1"), ("SDRAM_RTL_FILE", "{out}/ARTIFICIAL-UNUSED-RTL.v"),
               ("SDRAM_OUT", folder), ("SDRAM_PHASE_DEGREES", phase), ("SDRAM_CPU_FREQ_MHZ", cpu)] mode of (code, _, _) ->
     code == 0 and String.contains "PSDA_SEL(\"{bits}\")" (slurp "{folder}/pll.v")
     and String.contains "-phase {phase} " (slurp "{folder}/clocks.sdc")
     and Ok (field "phase_degrees" "{folder}/sdram-io-model.json") == throughOk C.real (Try.parseF64 phase))) [("burst-test", "54"), ("pipeline", "72")].
throughOk f result = case result of Ok x -> Ok (f x) | Err why -> Err why.

>! _ = C.folder out;
   _ = writeNow "{out}/results.json" "\{\"complete\": false, \"passed\": false}\n";
   profile = fixture (unwrap (J.parse (readPath "{here}/io_timing_gw2ar18_qn88.json")));
   controller = readPath "{here}/sdram.v";

   arithmetic = case audit profile of
       Err _ -> False
     | Ok m -> (case (M.renderSdc m True, M.renderSdc m False) of
           (Ok sdc, Ok single) ->
             m.complete and delaysAre m.delays "read" 2.8 6.1 and delaysAre m.delays "write" (0.0 - 0.9) 2.8
             and delaysAre m.delays "command" (0.0 - 0.9) 2.1 and delaysAre m.delays "dqm" (0.0 - 0.6) 1.9
             and edges m.period m.edge
             and Str.count "set_input_delay" sdc == 2 and Str.count "set_output_delay" sdc == 6 and Str.count "set_clock_uncertainty" sdc == 4
             and String.contains "-min -0.900000000" sdc and not (String.contains "-phase" sdc)
             and String.contains "-master_clock clk_sdram -divide_by 1 -add" sdc
             and String.contains "pll/memory/pll/CLKOUTP" sdc and String.contains "pll/pll_s2/CLKOUTP" single
             and String.contains "\"signoff\": false" (C.object 0 (M.modelFields m))
         | _ -> False);

   missing = List.map (fn key -> ("missing-{key}", case audit (bound key J.JNull profile) of
       Ok m -> not m.complete and List.any (fn name -> name == key) m.missing and refused (M.renderSdc m True)
     | Err _ -> False)) M.parameters;

   invalid = List.map (fn pair -> case pair of (name, value) -> ("invalid-number-{name}", refused (audit (bound "t_ac_max" value profile))))
     [("-1", J.JNum (0 - 1)), ("True", J.JBool True), ("nan", J.JReal "NaN"), ("inf", J.JReal "Infinity"), ("5.4", J.JStr "5.4")];

   shapes = List.all (fn doc -> refused (audit doc)) [J.JArr [], J.JNull, J.JObj [("schema_version", J.JNum 1)],
     J.set "parameters_ns" (J.JArr []) profile, J.set "qualification" (J.JArr []) profile];

   scope = refused (M.audit profile 72.0 135.0 4) and refused (M.audit profile 0.0 135.0 4) and refused (M.audit profile 54.0 360.0 4)
     and refused (audit (bound "clock_flight_min" (J.JNum 1) profile))
     and refused (audit (bound "t_oh_min" (J.JNum 8) profile))
     and incomplete (audit (setIn ["parameters_ns", "t_ac_max", "source"] (J.JStr "") profile))
     and incomplete (audit (setIn ["parameters_ns", "t_ac_max", "status"] (J.JStr "assumed") profile))
     and incomplete (M.audit profile 54.0 135.0 1)
     and incomplete (audit (setIn ["qualification", "status"] (J.JStr "unverified") profile))
     and incomplete (M.audit (setIn ["qualification", "burst_words"] (J.JBool True) profile) 54.0 135.0 1);

   ports = M.checkStaticPorts controller == Ok Unit
     and refused (M.checkStaticPorts (C.replaceOnce "assign SDRAM_CKE = 1'b1;" "assign SDRAM_CKE = dynamic;" controller))
     and refused (M.checkStaticPorts (C.replaceOnce "assign SDRAM_nCS = 1'b0;" "assign SDRAM_nCS = 1'b1;" controller));

   # Argument validation precedes report loading for the core frequency.
   report = "output/tangnano20k/sdram-pipeline-c72-m54-sd-fpr-trial3/impl/pnr/sdram_test.tr";
   guard = (case C.run ["sol", "boards/tangnano20k/check_gowin_timing.sol", "/not/read", "--freq-mhz", "nan"] 0 of (code, _, err) -> code == 2 and String.contains "finite and positive" err)
     and (not (present report) or (case C.run ["sol", "boards/tangnano20k/check_gowin_timing.sol", report, "--freq-mhz", "72", "--memory-freq-mhz", "inf"] 0 of
       (code, _, err) -> code == 2 and String.contains "finite and positive" err));

   synthetic = "{out}/ARTIFICIAL-TEST-PROFILE.json";
   _ = writeNow synthetic (M.pyJson 0 profile + "\n");
   cli = "{out}/cli";
   _ = C.folder cli;
   command = ["sol", "{here}/io_timing.sol", "--freq-mhz", "54", "--phase-degrees", "135", "--out", cli];
   plain = status command == 0 and not (present "{cli}/sdram-io.sdc");
   _ = writeNow "{cli}/sdram-io.sdc" "STALE CONSTRAINTS";
   stale = (case C.run (List.concat [command, ["--emit-sdc"]]) 0 of (code, _, err) -> code == 2 and String.contains "model incomplete" err) and not (present "{cli}/sdram-io.sdc");
   emitted = status (List.concat [command, ["--profile", synthetic, "--emit-sdc", "--split-clock"]]) == 0 and field "constraints_emitted" "{cli}/sdram-io-model.json" == "true";
   _ = writeNow "{out}/invalid.json" "[]";
   badProfile = status (List.concat [command, ["--profile", "{out}/invalid.json", "--emit-sdc"]]) == 2 and not (present "{cli}/sdram-io.sdc")
     and field "model_complete" "{cli}/sdram-io-model.json" == "false";
   retained = slurp "{cli}/sdram-io-model.json";
   selfRead = status (List.concat [command, ["--profile", "{cli}/sdram-io-model.json", "--emit-sdc"]]) == 2 and slurp "{cli}/sdram-io-model.json" == retained;

   common = [("SDRAM_CPU_FREQ_MHZ", "72"), ("SDRAM_FREQ_MHZ", "54"), ("SDRAM_RVC", "1"), ("SDRAM_GENERATE_ONLY", "1")];
   strict = case build (List.concat [common, [("SDRAM_REQUIRE_IO_MODEL", "1"), ("SDRAM_RTL_FILE", "/definitely/not/a/rtl/file"), ("SDRAM_OUT", "{out}/strict-build")]]) "pipeline" of
     (code, _, err) -> code != 0 and String.contains "model incomplete" err and not (String.contains "SDRAM_RTL_FILE does not exist" err);
   rtl = "{out}/ARTIFICIAL-UNUSED-RTL.v";
   _ = writeNow rtl "// generate-only fixture\n";
   internal = case build (List.concat [common, [("SDRAM_REQUIRE_IO_MODEL", "0"), ("SDRAM_RTL_FILE", rtl), ("SDRAM_OUT", "{out}/internal-build")]]) "pipeline" of
     (code, printed, _) -> code == 0 and String.contains "internal FPGA timing only" printed and not (present "{out}/internal-build/sdram-io.sdc");
   bounded = (case build (List.concat [common, [("SDRAM_REQUIRE_IO_MODEL", "0"), ("SDRAM_RTL_FILE", rtl), ("SDRAM_IO_PROFILE", synthetic), ("SDRAM_OUT", "{out}/bounded-build")]]) "pipeline" of
     (code, _, _) -> code == 0) and (sdc = slurp "{out}/bounded-build/clocks.sdc";
       String.contains "create_generated_clock -name sdram_io_clk" sdc and Str.count "set_input_delay" sdc == 2 and Str.count "set_output_delay" sdc == 6);

   aligned = List.all phaseCase [("0", "0000"), ("112.5", "0101"), ("135", "0110"), ("157.5", "0111"), ("225", "1010")];
   offStep = List.all (fn phase -> case build [("SDRAM_FREQ_MHZ", "54"), ("SDRAM_GENERATE_ONLY", "1"), ("SDRAM_RTL_FILE", "/must/not/read"),
       ("SDRAM_OUT", "{out}/phase-pipeline-225"), ("SDRAM_CPU_FREQ_MHZ", "72"), ("SDRAM_PHASE_DEGREES", phase)] "pipeline" of
     (code, _, err) -> code != 0 and String.contains "22.5-degree steps" err) ["-22.5", "22.6", "360", "nan", "inf"];

   cases = List.concat [[("independent-arithmetic-and-sdc", arithmetic)], missing, invalid, [
     ("invalid-profile-shapes", shapes), ("scope-provenance-ranges", scope), ("static-port-coverage-contract", ports),
     ("timing-guard-nonfinite-frequency", guard),
     ("cli-refusals-no-stale-sdc", plain and stale and emitted and badProfile and selfRead),
     ("build-preflight-before-clash-and-profile-integration", strict and internal and bounded),
     ("single-and-split-pll-sdc-phase-alignment-and-refusals", aligned and offStep)]];
   failed = L.concatMap (fn c -> case c of (name, ok) -> if ok then [] else [name]) cases;
   _ = if failed != [] then (_ = IO.stderrText "FAIL: {String.join ", " failed}\n"; Script.exit 1) else Unit;
   _ = writeNow "{out}/results.json" (C.object 0 [("complete", "true"), ("passed", "true"),
     ("cases", C.array 1 (List.map (fn c -> case c of (name, _) -> C.object 2 [("name", C.text name), ("passed", "true")]) cases)),
     ("source_sha256", C.object 1 (List.map (fn name -> (name, C.text (Hex.encode (Sha256.bytes (unwrap (readBytes "{here}/{name}"))))))
       ["io_timing.sol", "io_model.sol", "build.sh", "check_io_timing.sol"])),
     ("note", C.text "Artificial test bounds are not SDRAM specifications or I/O signoff.")] + "\n");
   print "PASS: {List.len cases} SDRAM I/O model, refusal and build-integration cases".
