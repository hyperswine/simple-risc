# Intent: compare a baseline and a candidate observed core through warm resets and holds.
# Run from the repository root:
#
#   sol boards/tangnano20k/sdram/check_pipeline_reset.sol --baseline FILE --candidate FILE --out DIRECTORY
#
# A shared fixed-latency memory model (pipeline_reset_tb.v) supplies a small
# arithmetic/load/store loop to both cores; valid retirements, fetches and side effects
# are compared. This complements, rather than replaces, the full cache/CDC guest
# regression (check_pipeline_rtl.sol). The negative control makes the candidate ignore
# warm resets and must be rejected after the first reset.
#
# The output directory holds results.json (written as not passed first), the two renamed
# cores, build.log, pass.log and negative.log.
# Exit status: 0; 1 for a failed check, with the reason on standard error; 2 for a wrong
# command line.
R = use "pipeline_rtl".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".

here = "boards/tangnano20k/sdram".
usage = "usage: check_pipeline_reset.sol --baseline FILE --candidate FILE --out DIRECTORY".
names = ["--baseline", "--candidate", "--out"].

option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" and String.startsWith "--" word then { o | bad = "argument {o.waiting}: expected one argument" }
  else if o.waiting != "" then { o | given = (o.waiting, word) :: o.given, waiting = "" }
  else if List.any (fn name -> name == word) names then { o | waiting = word }
  else if equals > 0 and List.any (fn name -> name == String.slice word 0 equals) names then { o | given = (String.slice word 0 equals, String.slice word (equals + 1) (String.len word)) :: o.given }
  else { o | bad = "unrecognized arguments: {word}" }.
valueOf name o = case L.find (fn pair -> case pair of (key, _) -> key == name) o.given of Some (_, text) -> text | None -> "".
check o =
  missing = List.filter (fn name -> valueOf name o == "") names;
  if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
  else if missing != [] then "the following arguments are required: {String.join ", " missing}" else "".

give why = _ = IO.stderrText "{why}\n"; 1.
# The receipt as Python's json.dumps(indent=2) wrote it: no line end after the last brace.
save out doc = writeNow "{out}/results.json" (C.pyJson 0 doc).

checked o =
  root = String.trim (C.must ["pwd", "-P"] 0);
  absolute = fn path -> C.resolved (if String.startsWith "/" path then path else "{root}/{path}");
  out = absolute (valueOf "--out" o);
  bench = "{root}/{here}/pipeline_reset_tb.v";
  cores = List.map (fn name -> (name, absolute (valueOf "--{name}" o))) ["baseline", "candidate"];
  _ = C.folder out;
  texts = List.map (fn core -> case core of (name, path) -> R.renamedCore name (readPath path)) cores;
  case L.find (fn text -> case text of Err _ -> True | Ok _ -> False) texts of
      Some (Err why) -> give why
    | _ -> (
        _ = List.map (fn pair -> case pair of ((name, _), Ok text) -> writeNow "{out}/{name}.sv" text | _ -> Unit) (L.zip cores texts);
        receipt = J.JObj [("passed", J.JBool False),
          ("sources", J.JObj (List.map (fn core -> case core of (name, path) -> (name, J.JObj [("path", J.JStr path), ("sha256", J.JStr (Hex.encode (Sha256.bytes (unwrap (readBytes path)))))])) cores)),
          ("testbench_sha256", J.JStr (Hex.encode (Sha256.bytes (unwrap (readBytes bench)))))];
        _ = save out receipt;
        build = ["verilator", "--binary", "--timing", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style", "--top-module", "reset_equivalence_tb",
                 "--Mdir", "{out}/obj", "-j", "4", "{out}/baseline.sv", "{out}/candidate.sv", bench];
        case C.into "{out}/build.log" 0 build of
            (0, _) -> (
              executable = "{out}/obj/Vreset_equivalence_tb";
              # (name of the log, extra arguments): the second run must fail.
              runs = List.map (fn run -> case run of (name, extra) -> (name, C.into "{out}/{name}.log" 120000 (executable :: extra))) [("pass", []), ("negative", ["+IGNORE_CANDIDATE_RESET"])];
              wrong = L.concatMap (fn run -> case run of (name, (code, why)) ->
                if code < 0 then ["the {name} run did not finish: {why}"]
                else if name == "pass" then (if code == 0 and C.holds "PASS: reset equivalence" "{out}/pass.log" then [] else ["the cores differ (exit {code}); see {out}/pass.log\n{C.tail "{out}/pass.log"}"])
                else (if code != 0 and C.holds "mismatch" "{out}/negative.log" and C.holds "epoch=1" "{out}/negative.log" then []
                      else ["a candidate that ignores warm resets was not rejected in the first epoch (exit {code}); see {out}/negative.log\n{C.tail "{out}/negative.log"}"])) runs;
              case wrong of
                  why :: _ -> give why
                | [] -> (
                    _ = List.map (fn run -> case run of (name, _) -> C.show "{out}/{name}.log") runs;
                    _ = save out (J.set "passed" (J.JBool True) (List.fold (fn doc run -> case run of (name, (code, _)) ->
                          J.set name (J.JObj [("returncode", J.JNum code), ("output_sha256", J.JStr (C.fileDigest "{out}/{name}.log"))]) doc) receipt runs));
                    _ = print "PASS: ignored warm reset is rejected by equivalence monitor";
                    0))
          | (code, why) -> give "verilator {if code < 0 then "did not finish: {why}" else "exited {code}"}; see {out}/build.log\n{C.tail "{out}/build.log"}").

>! o = List.fold option { given = [], waiting = "", bad = "" } (args Unit);
   Script.exit (if check o != "" then (_ = IO.stderrText "{usage}\ncheck_pipeline_reset.sol: error: {check o}\n"; 2) else checked o).
