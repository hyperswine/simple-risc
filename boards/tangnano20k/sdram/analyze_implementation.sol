# Intent: extract Gowin resource, high-fanout and worst-path evidence from a finished build,
# without rebuilding. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/analyze_implementation.sol BUILD --out REPORT.json
#       [--generated CPU.v --layout LAYOUT.json --register-layout REGISTER=TYPE ...]
#
# BUILD is a Gowin output directory containing impl/. --generated is the exact generated CPU
# RTL, --layout the JSON that `cabal run -v0 pipeline-layout` prints, and each
# --register-layout an explicit register ownership binding, checked against the generated
# width; the three go together and add field attribution to the worst paths.
# Exit status: 0; 1 with the reason on standard error for a report that is malformed or
# incomplete; 2 for a wrong command line.
I = use "implementation".
C = use "checks".
J = use "std/jsondoc".

usage = "usage: analyze_implementation.sol BUILD --out REPORT.json [--generated CPU.v --layout LAYOUT.json --register-layout REGISTER=TYPE ...]".
fail status why = _ = IO.stderrText "{why}\n"; status.

valued = ["--out", "--generated", "--layout", "--register-layout"].
given name value o =
  if name == "--out" then { o | out = value } else if name == "--generated" then { o | generated = value }
  else if name == "--layout" then { o | layout = value } else { o | bindings = List.concat [o.bindings, [value]] }.
option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" then given o.waiting word { o | waiting = "" }
  else if List.any (fn name -> name == word) valued then { o | waiting = word }
  else if equals > 0 and List.any (fn name -> name == String.slice word 0 equals) valued then given (String.slice word 0 equals) (String.slice word (equals + 1) (String.len word)) o
  else if String.startsWith "-" word then { o | bad = "unrecognized arguments: {word}" }
  else if o.build == "" then { o | build = word }
  else { o | bad = "unrecognized arguments: {word}" }.

hashed path = (C.resolved path, J.JStr (Hex.encode (Sha256.bytes (unwrap (readBytes path))))).
slurp path = readPath path.

go o =
  netlist = "{o.build}/impl/gwsynthesis/sdram_test.vg";
  timing = "{o.build}/impl/pnr/sdram_test.tr";
  utilization = "{o.build}/impl/pnr/sdram_test.rpt.txt";
  case I.analyzeText (slurp netlist) (slurp timing) (slurp utilization) of
      Err why -> fail 1 why
    | Ok analysis -> (
        inputs = [("inputs", J.JObj (List.map hashed [netlist, timing, utilization]))];
        attributed = if o.layout == "" then Ok ([], inputs) else (case I.attribute analysis.found (I.endsOf analysis.paths) (slurp o.generated) (slurp o.layout) o.bindings of
            Err why -> Err why
          | Ok (ends, bound) -> Ok (ends, List.concat [inputs, [("field_attribution", J.JObj [("bindings", J.JObj bound),
              ("generated_sha256", J.JStr (Hex.encode (Sha256.bytes (unwrap (readBytes o.generated))))),
              ("layout_sha256", J.JStr (Hex.encode (Sha256.bytes (unwrap (readBytes o.layout))))), ("contract", J.JStr I.contract)])]]));
        case attributed of
            Err why -> fail 1 why
          | Ok (ends, more) -> (
              _ = C.must ["sh", "-c", "mkdir -p \"$(dirname \"$1\")\"", "sh", o.out] 0;
              _ = writeNow o.out (C.pyJson 0 (I.reportJson analysis ends more) + "\n");
              _ = print "Logic {analysis.logic}, registers {analysis.registers}, Fmax {C.fixed 3 (unwrap (Try.parseF64 analysis.fmax))} MHz";
              0)).

>! o = List.fold option { build = "", out = "", generated = "", layout = "", bindings = [], waiting = "", bad = "" } (args Unit);
   some = o.generated != "" or o.layout != "" or List.len o.bindings > 0;
   every = o.generated != "" and o.layout != "" and List.len o.bindings > 0;
   wrong = if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
           else if o.build == "" or o.out == "" then "the following arguments are required: build, --out"
           else if some and not every then "field attribution requires --generated, --layout and --register-layout together" else "";
   Script.exit (if wrong != "" then fail 2 "{usage}\nanalyze_implementation.sol: error: {wrong}" else go o).
