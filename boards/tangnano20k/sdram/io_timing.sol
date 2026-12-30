# Intent: audit the sourced SDRAM I/O model for one build and, when asked, emit its bounded
# SDC. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/io_timing.sol --freq-mhz MHZ --phase-degrees DEGREES --out DIRECTORY
#       [--profile FILE] [--split-clock] [--burst-words 1|4] [--emit-sdc]
#
# Writes DIRECTORY/sdram-io-model.json, and DIRECTORY/sdram-io.sdc with --emit-sdc when the
# model is complete and verified. --emit-sdc with an incomplete model fails, before any
# synthesis. A failed or incomplete run never leaves constraints from an older run behind.
# Exit status: 0, or 2 with the reason on standard error.
M = use "io_model".
C = use "checks".
J = use "std/jsondoc".

usage = "usage: io_timing.sol --freq-mhz MHZ --phase-degrees DEGREES --out DIRECTORY [--profile FILE] [--split-clock] [--burst-words 1|4] [--emit-sdc]".
here = "boards/tangnano20k/sdram".

defaults = { profile = "{here}/io_timing_gw2ar18_qn88.json", freq = "", phase = "", out = "", split = False, burst = "4", emit = False, waiting = "", bad = "" }.
valued = ["--profile", "--freq-mhz", "--phase-degrees", "--out", "--burst-words"].
given name value o =
  if name == "--profile" then { o | profile = value } else if name == "--freq-mhz" then { o | freq = value }
  else if name == "--phase-degrees" then { o | phase = value } else if name == "--out" then { o | out = value }
  else { o | burst = value }.
option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" then given o.waiting word { o | waiting = "" }
  else if word == "--split-clock" then { o | split = True }
  else if word == "--emit-sdc" then { o | emit = True }
  else if List.any (fn name -> name == word) valued then { o | waiting = word }
  else if equals > 0 and List.any (fn name -> name == String.slice word 0 equals) valued
    then given (String.slice word 0 equals) (String.slice word (equals + 1) (String.len word)) o
  else { o | bad = "unrecognized arguments: {word}" }.

# A frequency or phase as given. "nan" and "inf" are numbers the audit refuses, so they go
# on as a value it refuses rather than as a wrong command line.
float : String -> Option F64 .
float text = case Try.parseF64 text of
    Ok x -> Some x
  | Err _ -> if List.any (fn word -> word == String.lower text) ["nan", "inf", "-inf", "+inf", "infinity", "-infinity", "+nan", "-nan"] then Some (0.0 - 1.0) else None.

stated value = case value of Some _ -> True | None -> False.

# A path as one absolute name without links, when its folder exists; else as given.
resolved path = case C.run ["sh", "-c", "cd \"$(dirname \"$1\")\" 2>/dev/null && printf '%s/%s' \"$(pwd -P)\" \"$(basename \"$1\")\"", "sh", path] 0 of
  (status, out, _) -> if status == 0 then out else path.

# End the run with a message and a status; the last line only gives it the caller's type.
quit status why = _ = IO.stderrText "{why}\n"; _ = Script.exit status; error why.

>! o = List.fold option defaults (args Unit);
   wrong = if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
           else if o.freq == "" or o.phase == "" or o.out == "" then "the following arguments are required: --freq-mhz, --phase-degrees, --out"
           else if not (stated (float o.freq)) then "argument --freq-mhz: invalid float value: '{o.freq}'"
           else if not (stated (float o.phase)) then "argument --phase-degrees: invalid float value: '{o.phase}'"
           else if o.burst != "1" and o.burst != "4" then "argument --burst-words: invalid choice: '{o.burst}' (choose from 1, 4)" else "";
   _ = if wrong != "" then quit 2 "{usage}\nio_timing.sol: error: {wrong}" else Unit;
   sdc = "{o.out}/sdram-io.sdc";
   manifest = "{o.out}/sdram-io-model.json";
   profilePath = resolved o.profile;
   _ = if profilePath == resolved sdc or profilePath == resolved manifest then quit 2 "{usage}\nio_timing.sol: error: input profile must be separate from generated output files" else Unit;
   _ = C.folder o.out;
   # A failed or missing model must not leave constraints from an older run.
   _ = C.must ["rm", "-f", sdc, manifest] 0;
   freq = case float o.freq of Some x -> x | None -> 0.0;
   phase = case float o.phase of Some x -> x | None -> 0.0;
   controller = readBytes "{here}/sdram.v";
   contents = case C.run ["test", "-f", o.profile] 0 of (0, _, _) -> readBytes o.profile | _ -> Err "no such file: {o.profile}";
   outcome = case (controller, contents) of
       (Err why, _) -> Err why
     | (_, Err why) -> Err why
     | (Ok rtl, Ok bytes) -> (case M.checkStaticPorts (Utf8.decodeReplace rtl) of
           Err why -> Err why
         | Ok _ -> (case Utf8.decode bytes of
               Err why -> Err why
             | Ok text -> (case J.parse text of
                   Err why -> Err why
                 | Ok doc -> (case M.audit doc freq phase (if o.burst == "1" then 1 else 4) of
                       Err why -> Err why
                     | Ok model -> Ok (model, Hex.encode (Sha256.bytes bytes), Hex.encode (Sha256.bytes rtl))))));
   _ = case outcome of
       Err why -> (_ = writeNow manifest (C.object 0 [("model_complete", "false"), ("signoff", "false"), ("error", C.text why)] + "\n"); quit 2 why)
     | Ok (model, profileHash, controllerHash) ->
         (emitted = if o.emit and model.complete then (case M.renderSdc model o.split of Ok text -> text | Err _ -> "") else "";
          _ = if emitted != "" then writeNow sdc emitted else Unit;
          _ = writeNow manifest (C.object 0 (List.concat [M.modelFields model,
                [("profile_path", C.text profilePath), ("profile_sha256", C.text profileHash), ("controller_sha256", C.text controllerHash),
                 ("constraints_emitted", C.truth (emitted != ""))],
                if emitted != "" then [("constraints_sha256", C.text (C.digest emitted))] else []]) + "\n");
          if not model.complete then (
            if o.emit then quit 2 "SDRAM I/O model incomplete: {String.join ", " model.missing}"
            else print "SDRAM I/O model incomplete: {String.join ", " model.missing}")
          else if o.emit then print "Emitted bounded SDRAM I/O constraints: {sdc}; routed coverage still required"
          else print "SDRAM I/O model complete; audit only, constraints were not emitted");
   Script.exit 0.
