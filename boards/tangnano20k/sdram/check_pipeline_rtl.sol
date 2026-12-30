# Intent: execute the generated Clash pipeline with its real cache and a delayed RAM, in
# simulation. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_pipeline_rtl.sol [--generated DIRECTORY] [--compressed]
#       [--simulator iverilog|verilator] [--cache-ways 1|2] [--cache-line-bits 7..12]
#       [--cdc-bridge] [--boot-loader [--loader-command R|D|H|U] [--uart-bit-cycles N]
#       [--upload-pattern zero|ones|sequence [--upload-words N] [--raw-readback --rom-file FILE]]
#       [--pin-model [--pin-freq-mhz N] [--pin-phase-degrees D] [--pin-tac-ns T]]]
#       [--burst-rtl FILE] [--sdram-rtl FILE] [--timeout SECONDS] [--out DIRECTORY]
#
# Without --boot-loader the test bypasses UART upload with a two-instruction ROM and a
# preloaded image (pipeline_guest.S); UART Ctrl-C still travels through the actual receiver
# during a long cache miss, and three further runs must fail: a corrupted backend beat, a
# duplicated owned store and a cancelled store that reaches memory. With --boot-loader the
# actual ROM receives the image over the UART.
#
#   --generated         generated Clash directory (or one Verilog file); the usual one is
#                       SdramPipelineObserved-0, or -1 with --compressed
#   --compressed        an RV32IMC guest; pair it with a RISCV_COMPRESSED-generated top entity
#   --cache-line-bits   11 with --cache-ways 2 (or 12 with 1) is the production 64 KiB cache; 7 stresses small-cache conflicts
#   --cdc-bridge        cross into an offset half-speed backing-memory clock
#   --uart-bit-cycles   simulation-only UART timing; hardware timing is 868
#   --pin-model         actual burst controller plus functional SDRAM pins; requires --boot-loader
#   --loader-command    H checks the Base T/Q/V/H protocol; D an eight-word debug-ROM dump; U the I/U/C/G framed CRC32 upload
#   --upload-pattern    I/U/C only: never execute the uploaded pattern; check three readback CRCs and backing RAM
#   --raw-readback      verify diagnostic D raw words after the CRCs; needs an upload pattern and a diagnostic ROM
#   --timeout           guest simulation limit in seconds; 900 with --boot-loader, otherwise 240
#   --out               explicit isolated experiment output directory
#
# The output directory holds results.json (written as not passed first), the built guest,
# the simulator and pass.log; a run that fails leaves its output in last-run.log.
# Exit status: 0; 1 for a failed check, with the reason on standard error; 2 for a wrong
# command line.
R = use "pipeline_rtl".
P = use "perf".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".

# The failure of a check: the reason on standard error, then exit status 1.
give why = _ = IO.stderrText "{why}\n"; 1.
# A build tool that must succeed: its output, or the run ends here with what it said.
built out argv = case C.into "{out}/tool.log" 0 argv of
    (0, _) -> Unit
  | (code, why) -> (_ = IO.stderrText "{String.join " " argv}: {if code < 0 then why else "exit {code}"}\n{C.tail "{out}/tool.log"}\n"; _ = Script.exit 1; Unit).

checked o =
  root = String.trim (C.must ["pwd", "-P"] 0);
  absolute = fn path -> C.resolved (if String.startsWith "/" path then path else "{root}/{path}");
  compressed = R.on "--compressed" o;
  boot = R.on "--boot-loader" o;
  pins = R.on "--pin-model" o;
  cdc = R.on "--cdc-bridge" o;
  raw = R.on "--raw-readback" o;
  verilator = R.valueOf "--simulator" o "iverilog" == "verilator";
  command = R.valueOf "--loader-command" o "R";
  pattern = R.valueOf "--upload-pattern" o "";
  uploadWords = R.whole "--upload-words" o "512";
  bit = R.whole "--uart-bit-cycles" o "868";
  ways = R.valueOf "--cache-ways" o "2";
  lineBits = R.valueOf "--cache-line-bits" o "11";
  mhz = R.whole "--pin-freq-mhz" o "48";
  phaseText = R.phaseText o;
  tacText = R.tacText o;
  burstRtl = absolute (R.valueOf "--burst-rtl" o "{R.here}/burst_memory.v");
  sdramRtl = absolute (R.valueOf "--sdram-rtl" o "{R.here}/sdram.v");
  romFile = R.valueOf "--rom-file" o "";
  generated = absolute (R.valueOf "--generated" o "output/tangnano20k/sdram-generated/SdramPipelineObserved-{if compressed then 1 else 0}/SdramPipelineObserved.topEntity");
  given = case C.run ["test", "-f", generated] 0 of (0, _, _) -> [generated] | _ ->
    R.ascending (List.filter (fn line -> line != "") (String.lines (case C.run ["find", generated, "-maxdepth", "1", "-name", "*.v", "-type", "f"] 0 of (_, found, _) -> found)));
  texts = List.map readPath given;
  named = R.folderName o (if burstRtl != absolute "{R.here}/burst_memory.v" then R.stem burstRtl else "") (if sdramRtl != absolute "{R.here}/sdram.v" then R.stem sdramRtl else "");
  out = absolute (R.valueOf "--out" o named);
  if List.len given == 0 then give "No generated Clash Verilog in {generated}; build SdramPipelineObserved first."
  else (case P.requireObservations texts of
      Err why -> give why
    | Ok _ -> (
        _ = C.folder out;
        text = fn name -> if R.on name o then J.JStr (R.tidy (R.valueOf name o "")) else J.JNull;
        hashes = fn paths -> J.JObj (List.map (fn path -> (path, J.JStr (R.sha path))) paths);
        receipt = J.JObj [("passed", J.JBool False),
          ("requested", J.JObj [("generated", text "--generated"), ("out", text "--out"), ("compressed", J.JBool compressed), ("simulator", J.JStr (R.valueOf "--simulator" o "iverilog")),
            ("timeout", if R.on "--timeout" o then J.JNum (R.whole "--timeout" o "0") else J.JNull), ("cache_line_bits", J.JNum (R.whole "--cache-line-bits" o "11")), ("cache_ways", J.JNum (R.whole "--cache-ways" o "2")),
            ("cdc_bridge", J.JBool cdc), ("boot_loader", J.JBool boot), ("uart_bit_cycles", J.JNum bit), ("pin_model", J.JBool pins), ("pin_freq_mhz", J.JNum mhz),
            ("pin_phase_degrees", J.JReal phaseText), ("pin_tac_ns", J.JReal tacText),
            ("burst_rtl", J.JStr (if R.on "--burst-rtl" o then R.tidy (R.valueOf "--burst-rtl" o "") else burstRtl)), ("sdram_rtl", J.JStr (if R.on "--sdram-rtl" o then R.tidy (R.valueOf "--sdram-rtl" o "") else sdramRtl)),
            ("rom_file", text "--rom-file"), ("loader_command", J.JStr command), ("upload_pattern", if pattern == "" then J.JNull else J.JStr pattern),
            ("upload_words", J.JNum uploadWords), ("raw_readback", J.JBool raw)]),
          ("generated", hashes given),
          ("sources", hashes (List.concat [List.map (fn name -> "{root}/{R.here}/{name}") ["check_pipeline_rtl.sol", "pipeline_rtl.sol", "perf.sol", "pipeline_guest.S", "pipeline_loader_guest.S", "pipeline_cpu_tb.v",
            "pipeline_fence_assertions.v", "check_fence_assertion.sol", "checks.sol", "pipeline_cache.v", "clock_bridge.v"], [sdramRtl, burstRtl]]))];
        save = fn doc -> writeNow "{out}/results.json" (C.pyJson 0 doc + "\n");
        _ = save receipt;
        _ = built out ["sol", "{R.here}/check_fence_assertion.sol", "--out", "{out}/fence-assertion"];
        _ = C.show "{out}/tool.log";
        # Change only the UART reload constants, in simulation copies, never in the generated
        # synthesis source. This accelerates loader debugging.
        sources = if bit == 868 then given else (
          copies = List.map (fn pair -> case pair of (source, body) -> (case P.retimed "10'd867" "10'd{bit - 1}" body of (first, full) -> (case P.retimed "10'd433" "10'd{bit / 2 - 1}" first of (second, half) ->
            (_ = writeNow "{out}/{R.baseName source}" second; ("{out}/{R.baseName source}", second, full, half))))) (L.zip given texts);
          _ = if List.fold (fn sum copy -> case copy of (_, _, full, _) -> sum + full) 0 copies >= 6 and List.fold (fn sum copy -> case copy of (_, _, _, half) -> sum + half) 0 copies >= 1 then Unit
              else error "the UART divider constants are not where the simulation copy expects them";
          List.map (fn copy -> case copy of (path, _, _, _) -> path) copies);
        bodies = if bit == 868 then texts else List.map readPath sources;
        program = R.withProducts (readPath "{R.here}/{if boot then "pipeline_loader_guest.S" else "pipeline_guest.S"}");
        _ = writeNow "{out}/program.S" program;
        _ = writeNow "{out}/link.ld" R.link;
        _ = writeNow "{out}/rom.hex" (if romFile != "" then readPath romFile else if boot then readPath "boards/tangnano20k/bootrom/bootrom-sdram.hex"
              else String.join "\n" (List.concat [["800002b7", "00028067"], List.map (fn _ -> "00000013") (P.upTo 510)]) + "\n");
        _ = built out (List.concat [["riscv64-unknown-elf-gcc", "-march={if compressed then "rv32imc_zicsr_zifencei" else "rv32im_zicsr_zifencei"}", "-mabi=ilp32", "-mcmodel=medany", "-nostdlib", "-nostartfiles"],
              if compressed then ["-DRVC_GUEST"] else [], ["-Wl,--no-relax", "-T", "{out}/link.ld", "{out}/program.S", "-o", "{out}/program.elf"]]);
        _ = built out ["riscv64-unknown-elf-objcopy", "-O", "binary", "{out}/program.elf", "{out}/program.bin"];
        labels = if boot then [] else L.concatMap (fn line -> case String.words line of
            [address, kind, name] -> (if String.startsWith "effect_" name and R.isHex address and String.len kind == 1 then [(name, R.hexValue address)] else [])
          | _ -> []) (String.lines (C.must ["riscv64-unknown-elf-nm", "-n", "{out}/program.elf"] 0));
        place = fn wanted -> case L.find (fn pair -> case pair of (name, _) -> name == wanted) labels of Some (_, address) -> address | None -> 0 - 1;
        effects = ["effect_once", "effect_padding", "effect_skip"];
        _ = if boot or List.all (fn name -> place name >= 0) effects then Unit else (_ = Script.exit (give "the guest lacks an effect symbol: found {String.join ", " (List.map (fn pair -> case pair of (name, _) -> name) labels)}"); Unit);
        noted = if boot then receipt else J.set "effect_symbols" (J.JObj (List.map (fn pair -> case pair of (name, address) -> (name, J.JNum address)) labels)) receipt;
        # The image: the pattern, or the guest padded to whole words (read through a tool,
        # since a tool wrote it in this statement).
        image = if pattern != "" then R.patternBytes pattern uploadWords
                else (bytes = Bytes.toList (unwrap (Hex.decode (String.trim (C.must ["sh", "-c", "od -An -v -tx1 \"$1\" | tr -d ' \\n'", "sh", "{out}/program.bin"] 0))));
                      R.padded bytes);
        imageBytes = unwrap (Bytes.fromList image);
        _ = if pattern != "" then (case Proc.runNow (ProcessSpec ["perl", "-e", "open(F, '>', $ARGV[0]) or die $!; binmode F; print F pack('H*', join('', <STDIN>));", "{out}/upload.bin"] "" [] (Hex.encode imageBytes) 0) of _ -> Unit) else Unit;
        _ = writeNow "{out}/image.hex" (R.imageHex image);
        parameters = [("ROM_FILE", "\"{out}/rom.hex\""), ("EXPECT_TRAPS", "4"), ("LINE_BITS", lineBits), ("CACHE_WAYS", ways), ("LOADER_TEST", if boot then "1" else "0"),
          ("UART_BIT", "{bit}"), ("PIN_MODEL", if pins then "1" else "0"), ("CDC_BRIDGE", if cdc then "1" else "0"), ("PIN_FREQ_MHZ", "{mhz}"), ("PIN_PHASE_DEGREES", phaseText),
          ("PIN_TAC_NS", tacText), ("LOADER_DUMP", if command == "D" then "1" else "0"), ("LOADER_EXTENDED", if command == "H" then "1" else "0"), ("LOADER_FRAMED", if command == "U" then "1" else "0"),
          ("LOADER_UPLOAD_ONLY", if pattern != "" then "1" else "0"), ("LOADER_RAW_READBACK", if raw then "1" else "0")];
        rest = List.map (fn name -> "{root}/{R.here}/{name}") ["pipeline_fence_assertions.v", "pipeline_cache.v", "clock_bridge.v"];
        bench = "{root}/{R.here}/pipeline_cpu_tb.v";
        executable = if verilator then (
            # Clash's Verilog backend can emit identifiers such as "new" and "byte"; these
            # are legal Verilog identifiers but reserved in SystemVerilog.
            safe = List.map (fn pair -> case pair of (source, body) -> (_ = writeNow "{out}/sv-{R.baseName source}" (P.svSafe body); "{out}/sv-{R.baseName source}")) (L.zip sources bodies);
            # Non-boot 2-way 128-byte-line RTL trips a Verilator internal fault at -O3 after
            # UNOPTFLAT on cpu.popped_1. -O1 plus -Wno-UNOPTFLAT is the setting that has
            # compiled that geometry; boot-loader runs keep -O3. Use one thread: Verilator
            # 5.032 also faulted nondeterministically at -O1 -j 4 on a later CI run after a
            # successful one. Retry once if the compiler still hits an internal fault.
            build = List.concat [["verilator", "--binary", "--timing"], if boot then ["-O3"] else ["-O1", "-Wno-UNOPTFLAT"], ["-Wno-fatal", "-Wno-lint", "-Wno-style",
              "--top-module", "pipeline_cpu_tb", "--Mdir", "{out}/obj", "-j", "1"], List.map (fn pair -> case pair of (name, value) -> "-G{name}={value}") parameters,
              safe, rest, [sdramRtl, burstRtl, bench]];
            _ = case C.into "{out}/tool.log" 0 build of
                (0, _) -> Unit
              | _ -> if C.holds "internal fault" "{out}/tool.log" then built out build else built out ["sh", "-c", "cat \"$1\"; exit 1", "sh", "{out}/tool.log"];
            ["{out}/obj/Vpipeline_cpu_tb"])
          else (
            _ = built out (List.concat [["iverilog", "-g2005", "-s", "pipeline_cpu_tb"], L.concatMap (fn pair -> case pair of (name, value) -> ["-P", "pipeline_cpu_tb.{name}={value}"]) parameters,
              ["-o", "{out}/sim"], sources, rest, [sdramRtl, burstRtl, bench]]);
            ["vvp", "{out}/sim"]);
        common = List.concat [executable, ["+IMAGE={out}/image.hex", "+WORDS={List.len image / 4}"], if boot then [] else List.map (fn name -> "+{String.upper name}={R.hex8 (place name)}") effects];
        limit = 1000 * (if R.on "--timeout" o then R.whole "--timeout" o "1" else if boot then 900 else 240);
        expected = R.expectedLine boot command pattern;
        log = "{out}/last-run.log";
        case C.into log limit common of
            (0, _) -> (
              if not (C.holds expected log) then give "the simulation ended without \"{expected}\"; its output is in {log}\n{C.tail log}"
              else (
                _ = C.must ["mv", log, "{out}/pass.log"] 0;
                _ = C.show "{out}/pass.log";
                passed = List.fold (fn doc pair -> case pair of (key, value) -> J.set key value doc) noted [("passed", J.JBool True), ("output_sha256", J.JStr (C.fileDigest "{out}/pass.log")),
                  ("image_sha256", J.JStr (Hex.encode (Sha256.bytes imageBytes))), ("rom_sha256", J.JStr (C.fileDigest "{out}/rom.hex"))];
                if boot then (_ = save passed; 0)
                else (
                  # Three runs that must fail, each for its own reason. (name of the log, flag, what the output must say)
                  controls = [("corrupt", "CORRUPT", "guest failure stage=2"), ("duplicate_effect", "DUPLICATE_EFFECT", "duplicate owned store"), ("wrong_path_effect", "WRONG_PATH_EFFECT", "cancelled store reached memory")];
                  wrong = L.concatMap (fn control -> case control of (name, flag, diagnostic) -> (case C.into "{out}/{name}.log" 240000 (List.concat [common, ["+{flag}"]]) of
                      (0, _) -> ["+{flag} was accepted: the run passed; see {out}/{name}.log"]
                    | (code, why) -> if code < 0 then ["+{flag} did not finish: {why}"] else if C.holds diagnostic "{out}/{name}.log" then [] else ["+{flag} failed without \"{diagnostic}\"; see {out}/{name}.log"])) controls;
                  case wrong of
                      why :: _ -> give why
                    | [] -> (
                        _ = save (List.fold (fn doc pair -> case pair of (key, value) -> J.set key value doc) passed [("corrupt_rejected", J.JBool True),
                          ("corrupt_output_sha256", J.JStr (C.fileDigest "{out}/corrupt.log")), ("duplicate_store_rejected", J.JBool True), ("cancelled_store_rejected", J.JBool True)]);
                        _ = print "PASS: corrupt backend beat is rejected by the executing guest";
                        _ = print "PASS: duplicate and wrong-path store controls are rejected by the effect monitor";
                        0))))
          | (code, why) -> give "the simulation {if code < 0 then "did not finish: {why}" else "exited {code}"}; its output is in {log}\n{C.tail log}")).

>! o = R.parsed (args Unit);
   Script.exit (if R.check o != "" then (_ = IO.stderrText "{R.usage}\ncheck_pipeline_rtl.sol: error: {R.check o}\n"; 2) else checked o).
