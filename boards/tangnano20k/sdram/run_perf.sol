# Intent: measure where the SDRAM pipeline's cycles go, in simulation. Run from the
# repository root:
#
#   sol boards/tangnano20k/sdram/run_perf.sol IMAGE [--elf ELF] [--generated DIRECTORY]
#       [--cache-rtl FILE] [--bridge-rtl FILE] [--cpu-mhz 72] [--mem-mhz 54] [--single-clock]
#       [--line-bits 11] [--ways 1|2] [--write-update 0|1] [--start LINE] [--end LINE]
#       [--limit CYCLES] [--out DIRECTORY] [--build-only | --validate-only | --run-only]
#       [--jobs 2] [--timeout SECONDS] [--profile-cpu] [--stall-breakdown] [--split]
#       [--control-trace FILE] [--legacy-profile-20261028]
#
# Runs a preloaded RV32 image (a raw binary at 0x8000_0000, such as an FP-RISC Base image)
# on the generated CPU, the real cache, the optional clock bridge, the real burst controller
# and a functional SDRAM pin model (perf_tb.v), and prints cache-hold counters. The
# simulator is Verilator; the UART divider is shortened in a simulation copy of the
# generated Verilog only.
#
#   --elf               ELF for the text end (classifies code fills)
#   --single-clock      no bridge; memory runs on the CPU clock
#   --validate-only     check an existing build without executing it
#   --run-only          require matching source/configuration and binary hashes
#   --jobs              bounded Verilator C++ build parallelism
#   --timeout           wall-clock limit of the simulator execution, in seconds
#   --profile-cpu       count pipeline commits and redirects through named observation ports
#   --stall-breakdown   attribute every cycle to one issue-slot cause (implies --profile-cpu)
#   --split             also split hazards by producer and redirects by kind (implies --stall-breakdown)
#   --control-trace     with --split: write committed branches and jumps (pc word next) to this file
#   --legacy-profile-20261028   explicit historical replay of the frozen 2026-10-28 profiling layout
#
# The output directory holds results.json (written as not passed first, so a failed run
# leaves no earlier pass standing), build-manifest.json, build.log and run.log.
# Exit status: 0; 1 for a failed build or run, with the reason on standard error; 2 for a
# wrong command line.
P = use "perf".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Ord = use "std/order".

here = "boards/tangnano20k/sdram".
usage = "usage: run_perf.sol IMAGE [--elf ELF] [--generated DIRECTORY] [--cache-rtl FILE] [--bridge-rtl FILE] [--cpu-mhz MHZ] [--mem-mhz MHZ] [--single-clock] [--line-bits N] [--ways 1|2] [--write-update 0|1] [--start LINE] [--end LINE] [--limit CYCLES] [--out DIRECTORY] [--build-only | --validate-only | --run-only] [--jobs N] [--timeout SECONDS] [--profile-cpu] [--stall-breakdown] [--split] [--control-trace FILE] [--legacy-profile-20261028]".

flags = ["--single-clock", "--build-only", "--validate-only", "--run-only", "--profile-cpu", "--stall-breakdown", "--split", "--legacy-profile-20261028"].
valued = ["--elf", "--generated", "--cache-rtl", "--bridge-rtl", "--cpu-mhz", "--mem-mhz", "--line-bits", "--ways", "--write-update", "--start", "--end", "--limit", "--out", "--jobs", "--timeout", "--control-trace"].
option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" and String.startsWith "--" word then { o | bad = "argument {o.waiting}: expected one argument" }
  else if o.waiting != "" then { o | given = (o.waiting, word) :: o.given, waiting = "" }
  else if List.any (fn name -> name == word) flags then { o | given = (word, "yes") :: o.given }
  else if List.any (fn name -> name == word) valued then { o | waiting = word }
  else if equals > 0 and List.any (fn name -> name == String.slice word 0 equals) valued then { o | given = (String.slice word 0 equals, String.slice word (equals + 1) (String.len word)) :: o.given }
  else if String.startsWith "--" word or o.image != "" then { o | bad = "unrecognized arguments: {word}" }
  else { o | image = word }.
valueOf name o usual = case L.find (fn pair -> case pair of (key, _) -> key == name) o.given of Some (_, text) -> text | None -> usual.
on name o = valueOf name o "" != "".

real : String -> F64 .
real text = case Try.parseF64 text of Ok x -> x | Err _ -> 0.0 - 1.0.
isReal text = case Try.parseF64 text of Ok _ -> True | Err _ -> False.
isWhole text = case Str.toInt text of Ok _ -> True | Err _ -> False.
whole text = case Str.toInt text of Ok n -> n | Err _ -> 0.
finite : F64 -> Bool .
finite x = x == x and x - x == 0.0.

ascending : List String -> List String .
ascending names = L.sortWith (fn a b -> if a < b then Ord.Less else if a == b then Ord.Equal else Ord.Greater) names.
baseName path = case L.last (Str.split "/" path) of Some name -> name | None -> path.
stem path = case L.reverse (Str.split "." (baseName path)) of _ :: (first :: more) -> String.join "." (L.reverse (first :: more)) | _ -> baseName path.
sha path = Hex.encode (Sha256.bytes (unwrap (readBytes path))).
hex8 n = "{C.hex4 (n / 65536)}{C.hex4 (n % 65536)}".
hexValue text = List.fold (fn sum code -> sum * 16 + (if code >= 97 then code - 87 else if code >= 65 then code - 55 else code - 48)) 0 (Str.codes text).
isHex text = P.allOf (fn c -> (c >= 48 and c <= 57) or (c >= 97 and c <= 102)) text.

fail status why = _ = IO.stderrText "{why}\n"; status.
stop status = { status = status, out = "", base = J.JNull, start = "", end = "", cpu = "", stall = False, split = False, ran = "" }.

# A tool with its output in a file, in a folder, for at most `limit` milliseconds (0: no limit): its exit
# status, or why it did not finish (the reason alone, without the command line before it).
logged folder limit log argv = case Proc.runNow (ProcessSpec (List.concat [["sh", "-c", "log=\"$1\"; shift; exec \"$@\" > \"$log\" 2>&1", "sh", log], argv]) folder [] "" limit) of
    Ok (ProcessResult code _ _) -> Ok code
  | Err why -> Err (case L.last (Str.split "\": " why) of Some reason -> reason | None -> why).

# The word index just past .text, from the section table of an ELF.
textEnd elf = L.fold (fn found line -> case String.words line of
    words -> (case L.dropWhile (fn word -> word != ".text") words of
        _ :: ("PROGBITS" :: (address :: (offset :: (size :: _)))) -> (if found == 0 and isHex address and isHex offset and isHex size then (hexValue address + hexValue size - 2147483648) / 4 else found)
      | _ -> found)) 0 (String.lines (C.must ["riscv64-unknown-elf-readelf", "-SW", elf] 0)).

# The frozen 2026-10-28 layout declares these two wires.
declares words after text = List.any (fn line -> (tokens = String.words line;
  List.any (fn place -> case place of (at, word) -> word == "wire" and (case List.drop (at + 1) tokens of
      first :: rest -> (case (if after == "" then first :: rest else (if first == after then rest else [])) of
          name :: more -> name == "{words};" or (name == words and (case more of next :: _ -> String.startsWith ";" next | [] -> False))
        | [] -> False)
    | [] -> False)) (L.indexed tokens))) (String.lines text).

prepare o =
  cpu = real (valueOf "--cpu-mhz" o "72");
  mem = real (valueOf "--mem-mhz" o "54");
  timeout = real (valueOf "--timeout" o "1800");
  # A clock as the build and the receipt name it: a given one as a float, the usual one as
  # the whole number it is (so receipts of usual runs stay as they were).
  cpuText = if on "--cpu-mhz" o then C.real cpu else "72";
  memText = if on "--mem-mhz" o then C.real mem else "54";
  jobs = whole (valueOf "--jobs" o "2");
  lineBits = whole (valueOf "--line-bits" o "11");
  ways = valueOf "--ways" o "2";
  writeUpdate = valueOf "--write-update" o "1";
  limit = valueOf "--limit" o "800000000";
  start = valueOf "--start" o "DTREE BEGIN train=128 test=64 bins=8 depth=5 minLeaf=2";
  end = valueOf "--end" o "FPR EXIT 0";
  single = on "--single-clock" o;
  validateOnly = on "--validate-only" o;
  split = on "--split" o;
  stall = split or on "--stall-breakdown" o;
  legacy = on "--legacy-profile-20261028" o;
  profile = stall or on "--profile-cpu" o;
  root = String.trim (C.must ["pwd", "-P"] 0);
  absolute = fn path -> C.resolved (if String.startsWith "/" path then path else "{root}/{path}");
  generated = valueOf "--generated" o "{root}/output/tangnano20k/sdram-generated/SdramPipeline-1/SdramPipeline.topEntity";
  cacheRtl = valueOf "--cache-rtl" o "{here}/pipeline_cache.v";
  bridgeRtl = valueOf "--bridge-rtl" o "{here}/clock_bridge.v";
  elf = valueOf "--elf" o "";
  trace = valueOf "--control-trace" o "";
  out = absolute (valueOf "--out" o "output/tangnano20k/perf/{stem o.image}-{if single then "single" else "cdc"}-c{C.general cpu}-m{C.general mem}-l{lineBits}-k{ways}-w{writeUpdate}-{stem cacheRtl}");
  if not (finite cpu and cpu > 0.0 and finite mem and mem > 0.0 and finite timeout and timeout > 0.0) or jobs < 1 or lineBits < 7 or lineBits > 12
    then stop (fail 2 "{usage}\nrun_perf.sol: error: clocks, timeout and jobs must be positive; line-bits must be 7..12")
  else (
    _ = C.folder out;
    _ = if validateOnly then Unit else writeNow "{out}/results.json" "\{\"passed\": false}\n";
    sources = ascending (List.filter (fn line -> line != "") (String.lines (C.must ["find", generated, "-maxdepth", "1", "-name", "*.v", "-type", "f"] 0)));
    texts = List.map readPath sources;
    wrong = if trace != "" and not split then "--control-trace requires --split"
            else if stall and legacy then "--stall-breakdown needs the named observation ABI"
            else if legacy and not profile then "--legacy-profile-20261028 requires --profile-cpu" else "";
    ports = if not profile then Ok Unit
            else if legacy then (if declares "e2Moved" "[659:0]" (String.join "\n" texts) and declares "mCommits" "" (String.join "\n" texts) then Ok Unit else Err "archived profiling ABI mismatch; use named observations for current CPUs")
            else (case (P.requireObservations texts, if stall then P.requireSlotObservations texts else Ok Unit, if split then P.requireSplitObservations texts else Ok Unit) of
                (Err why, _, _) -> Err why
              | (_, Err why, _) -> Err why
              | (_, _, other) -> other);
    if List.len sources == 0 then stop (fail 1 "no generated Verilog in {generated}")
    else if wrong != "" then stop (fail 2 "{usage}\nrun_perf.sol: error: {wrong}")
    else (case ports of
        Err why -> stop (fail 1 why)
      | Ok _ -> (
          front = split and P.frontPort texts;
          # The simulation copies: the UART divider shortened, reserved identifiers renamed.
          copies = List.map (fn pair -> case pair of (source, text) -> (case P.retimed "10'd867" "10'd31" text of (first, full) -> (case P.retimed "10'd433" "10'd15" first of (second, half) ->
            (_ = if full >= 6 and half >= 1 then Unit else error "{source}: the UART divider constants are not where the simulation copy expects them ({full} of 10'd867, {half} of 10'd433)";
             _ = writeNow "{out}/{baseName source}" (P.svSafe second);
             "{out}/{baseName source}")))) (L.zip sources texts);
          _ = writeNow "{out}/rom.hex" (String.join "\n" (List.concat [["800002b7", "00028067"], List.map (fn _ -> "00000013") (P.upTo 510)]) + "\n");
          # The image as one 32-bit little-endian word a line, the last padded with zero bytes.
          raw = Bytes.toList (unwrap (readBytes o.image));
          lines = case List.fold (fn state byte -> case state of (held, done) -> (case held of
              [c, b, a] -> ([], "{hex8 (a + 256 * b + 65536 * c + 16777216 * byte)}" :: done)
            | _ -> (byte :: held, done))) ([], []) (List.concat [raw, List.map (fn _ -> 0) (P.upTo ((4 - List.len raw % 4) % 4))]) of (_, done) -> L.reverse done;
          words = List.len lines;
          _ = writeNow "{out}/image.hex" (String.join "\n" lines + "\n");
          text_end = if elf == "" then 0 else textEnd elf;
          binary = "{out}/obj/Vperf_tb";
          build = List.concat [
            ["verilator", "--binary", "--timing", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style", "--top-module", "perf_tb", "--Mdir", "{out}/obj", "-j", "{jobs}",
             "-GROM_FILE=\"{out}/rom.hex\"", "-GCDC_BRIDGE={if single then 0 else 1}", "-GCPU_MHZ={cpuText}", "-GMEM_MHZ={memText}",
             "-GPROFILE_CPU={if profile then 1 else 0}", "-GLINE_BITS={lineBits}", "-GWAYS={ways}", "-GWRITE_UPDATE={writeUpdate}"],
            if legacy then ["-DLEGACY_PROFILE_20261028"] else [],
            if profile and not legacy then ["-DNAMED_PIPELINE_OBSERVATIONS"] else [],
            if stall then ["-DNAMED_SLOT_OBSERVATIONS"] else [],
            if split then ["-DNAMED_SPLIT_OBSERVATIONS"] else [],
            if split and front then ["-DNAMED_FRONT_OBSERVATIONS"] else [],
            copies, [absolute cacheRtl, absolute bridgeRtl, "{root}/{here}/sdram.v", "{root}/{here}/burst_memory.v", "{root}/{here}/perf_tb.v"]];
          hashes = fn paths -> J.JObj (List.map (fn path -> (absolute path, J.JStr (sha path))) paths);
          config = J.JObj [("cpu_mhz", J.JReal cpuText), ("mem_mhz", J.JReal memText), ("cdc", J.JBool (not single)),
            ("line_bits", J.JNum lineBits), ("ways", J.JNum (whole ways)), ("write_update", J.JNum (whole writeUpdate)), ("profile_cpu", J.JBool profile),
            ("profile_abi", if not profile then J.JNull else J.JStr (if legacy then "legacy-20261028" else if split then "named-v3" else if stall then "named-v2" else "named-v1")),
            ("image_sha256", J.JStr (sha o.image)), ("elf_sha256", if elf == "" then J.JNull else J.JStr (sha elf)),
            ("generated", hashes sources),
            ("inputs", hashes [cacheRtl, bridgeRtl, "{here}/perf_tb.v", "{here}/sdram.v", "{here}/burst_memory.v", "{here}/run_perf.sol", "{here}/perf.sol", "{here}/checks.sol"])];
          receiptPath = "{out}/build-manifest.json";
          # (why the build cannot be used, the text of its receipt)
          receipt = if on "--run-only" o or validateOnly then (
              text = case C.run ["test", "-f", receiptPath] 0 of (0, _, _) -> readPath receiptPath | _ -> "";
              stored = case J.parse text of Ok doc -> doc | Err _ -> J.JNull;
              matches = within ["ready"] stored == "true" and within ["configuration"] stored == J.render config
                and (case C.run ["test", "-f", binary] 0 of (0, _, _) -> within ["binary_sha256"] stored == J.render (J.JStr (C.fileDigest binary)) | _ -> False);
              (if matches then "" else "simulation binary/source/configuration mismatch; rebuild before running", text))
            else (
              _ = writeNow receiptPath "\{\"ready\": false}\n";
              case logged root 0 "{out}/build.log" build of
                  Ok 0 -> (text = C.pyJson 0 (J.JObj [("ready", J.JBool True), ("configuration", config), ("binary_sha256", J.JStr (C.fileDigest binary))]) + "\n";
                           _ = writeNow receiptPath text; ("", text))
                | Ok _ -> (_ = Proc.streamNow (ProcessSpec ["tail", "-c", "4000", "{out}/build.log"] "" [] "" 0); ("verilator build failed", ""))
                | Err why -> ("verilator build did not finish: {why}", ""));
          case receipt of (refused, receiptText) ->
            if refused != "" then stop (fail 1 refused)
            else if validateOnly then (_ = print "Validated build: {out}"; stop 0)
            else if on "--build-only" o then (_ = print "Built: {out}"; stop 0)
            else (
              base = J.JObj [("passed", J.JBool False), ("configuration", config), ("build_manifest_sha256", J.JStr (C.digest receiptText)),
                             ("start", J.JStr start), ("end", J.JStr end), ("cycle_limit", J.JNum (whole limit))];
              _ = writeNow "{out}/results.json" (C.pyJson 0 base + "\n");
              ran = case logged out (Num.round (timeout * 1000.0)) "{out}/run.log" (List.concat [
                  [binary, "+IMAGE={out}/image.hex", "+WORDS={words}", "+TEXT_END={text_end}", "+START={start}", "+END={end}", "+LIMIT={limit}"],
                  if trace == "" then [] else ["+CONTROL_TRACE={absolute trace}"]]) of
                Ok 0 -> ""
              | Ok code -> "simulator exited {code}; see {out}/run.log"
              | Err why -> "simulator did not finish: {why}";
              { status = 0 - 1, out = out, base = base, start = start, end = end, cpu = C.real cpu, stall = stall, split = split, ran = ran })))).

within path doc = case J.path path doc of Ok value -> J.render value | Err _ -> "absent".

# The run's log is read here, in a statement after the one whose child wrote it.
finish plan =
  if plan.status >= 0 then plan.status
  else (
    output = readPath "{plan.out}/run.log";
    measured = if plan.ran != "" then Err plan.ran else P.measure output plan.start plan.end (real plan.cpu) plan.stall plan.split;
    case measured of
        Err why -> (_ = writeNow "{plan.out}/results.json" (C.pyJson 0 (J.set "error" (J.JStr why) plan.base) + "\n"); fail 1 why)
      | Ok found -> (
          # "passed" keeps its first place; output_sha256 goes after the two rates, as before.
          fields = List.concat [[("passed", J.JBool True)], List.take 3 found.fields, [("output_sha256", J.JStr (sha "{plan.out}/run.log"))], List.drop 3 found.fields];
          _ = writeNow "{plan.out}/results.json" (C.pyJson 0 (List.fold (fn doc pair -> case pair of (key, value) -> J.set key value doc) plan.base fields) + "\n");
          _ = IO.stdoutText output;
          _ = if plan.stall then print (P.formatBreakdown found.rows found.metrics) else Unit;
          _ = if plan.split then print (P.formatSplit found.hazards found.redirects found.metrics) else Unit;
          _ = print "logs: {plan.out}";
          0)).

check o =
  stages = List.filter (fn name -> on name o) ["--build-only", "--validate-only", "--run-only"];
  float = fn name -> valueOf name o "1" == "nan" or isReal (valueOf name o "1");
  if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
  else if o.image == "" then "the following arguments are required: image"
  else if List.len stages > 1 then "argument {String.join ": not allowed with argument " (L.reverse (List.take 2 stages))}"
  else (case L.find (fn name -> not (float name)) ["--cpu-mhz", "--mem-mhz", "--timeout"] of
      Some name -> "argument {name}: invalid float value: '{valueOf name o ""}'"
    | None -> (case L.find (fn name -> not (isWhole (valueOf name o "1"))) ["--line-bits", "--ways", "--write-update", "--limit", "--jobs"] of
        Some name -> "argument {name}: invalid int value: '{valueOf name o ""}'"
      | None -> if not (List.any (fn choice -> choice == valueOf "--ways" o "2") ["1", "2"]) then "argument --ways: invalid choice: {valueOf "--ways" o ""} (choose from 1, 2)"
                else if not (List.any (fn choice -> choice == valueOf "--write-update" o "1") ["0", "1"]) then "argument --write-update: invalid choice: {valueOf "--write-update" o ""} (choose from 0, 1)" else "")).

plan =
  >! o = List.fold option { image = "", given = [], waiting = "", bad = "" } (args Unit);
     if check o != "" then stop (fail 2 "{usage}\nrun_perf.sol: error: {check o}") else prepare o.

>! Script.exit (finish plan).
