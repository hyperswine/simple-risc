# Intent: the formal gate. Runs each Maude model and holds every named search in it to its
# own expected result: safety, mutations and reachability (formal_gate.sol has the list).
# Run from the repository root:
#
#   sol formal/check_formal.sol [--models FILE...] [--out DIRECTORY] [--timeout SECONDS] [--dir DIRECTORY]
#
# --out (default output/formal) gets results.json and one log per model. results.json is
# written as incomplete before anything runs, so a run that fails or cannot start never
# leaves an earlier success standing. --dir (default formal) is where the model files are;
# the gate's tests use it to run changed copies of a model.
# Exit status: 0 when every search passed, 1 otherwise, 2 for a wrong command line.
G = use "formal_gate".
C = use "../boards/tangnano20k/sdram/checks".
L = use "std/list".

usage = "usage: check_formal.sol [--models FILE...] [--out DIRECTORY] [--timeout SECONDS] [--dir DIRECTORY]".

defaults = { models = [], out = "output/formal", timeout = "300", dir = "formal", waiting = "", bad = "" }.
option o word =
  if o.bad != "" then o
  else if word == "--models" or word == "--out" or word == "--timeout" or word == "--dir" then { o | waiting = word }
  else if o.waiting == "--out" then { o | out = word, waiting = "" }
  else if o.waiting == "--timeout" then { o | timeout = word, waiting = "" }
  else if o.waiting == "--dir" then { o | dir = word, waiting = "" }
  else if o.waiting == "--models" and not (String.startsWith "--" word) then (
    if G.expectedOf word == None then { o | bad = "argument --models: invalid choice: '{word}'" } else { o | models = List.concat [o.models, [word]] })
  else { o | bad = "unrecognized arguments: {word}" }.

check triple = case triple of (name, outcome, states) ->
  C.object 4 [("name", C.text name), ("expected", C.text outcome), ("passed", C.truth True),
              ("states", case states of Some n -> C.number n | None -> "null")].
model entry = case entry of (file, digest, checks) ->
  C.object 2 [("file", C.text file), ("sha256", C.text digest), ("checks", C.array 3 (List.map check checks))].
report complete models problem = C.object 0 (List.concat [
  [("complete", C.truth complete), ("models", C.array 1 (List.map model models))],
  if problem == "" then [] else [("error", C.text problem)]]) + "\n".

# One model file: its log is written whatever happens; Ok (file, sha256, checks) or why not.
examine o limit file =
  path = "{o.dir}/{file}";
  case Proc.runNow (ProcessSpec ["maude", "-no-banner", path] "" [] "" limit) of
      Err why -> (_ = writeNow "{o.out}/{file}.log" ""; Err "{file}: {why}")
    | Ok (ProcessResult status out err) ->
        (_ = writeNow "{o.out}/{file}.log" (out + err);
         if status != 0 then Err "{file}: Maude exited {status}"
         else case G.validateSearches (out + err) (case G.expectedOf file of Some expected -> expected | None -> []) of
             Err why -> Err why
           | Ok checks -> (_ = print "PASS: {file}: {List.len checks} individually checked searches";
                           Ok (file, Hex.encode (Sha256.bytes (unwrap (readBytes path))), checks))).

>! o = List.fold option defaults (args Unit);
   wrong = if o.bad != "" then o.bad
           else if o.waiting != "" and not (o.waiting == "--models" and o.models != []) then "argument {o.waiting}: expected an argument"
           else case Try.parseInt o.timeout of Ok n -> (if n > 0 then "" else "--timeout must be positive") | Err _ -> "argument --timeout: invalid int value: '{o.timeout}'";
   _ = if wrong != "" then (_ = IO.stderrText "{usage}\ncheck_formal.sol: error: {wrong}\n"; Script.exit 2) else Unit;
   # By its full path: the folder and the incomplete report must be written even when the
   # search path holds nothing, which is how a missing Maude is tested.
   _ = C.must ["/bin/mkdir", "-p", o.out] 0;
   _ = writeNow "{o.out}/results.json" (report False [] "");
   models = if o.models == [] then List.map (fn entry -> case entry of (file, _) -> file) G.cases else o.models;
   limit = (case Try.parseInt o.timeout of Ok n -> n | Err _ -> 300) * 1000;
   hasMaude = case Proc.runNow (ProcessSpec ["maude", "--version"] "" [] "" 10000) of Ok _ -> True | Err _ -> False;
   (done, problem) = if not hasMaude then ([], "Maude is required: https://maude.cs.illinois.edu/")
     else List.fold (fn state file -> case state of (passed, why) ->
       if why != "" then (passed, why)
       else (case examine o limit file of Ok entry -> (List.concat [passed, [entry]], "") | Err found -> (passed, found))) ([], "") models;
   _ = writeNow "{o.out}/results.json" (report (problem == "") done problem);
   _ = if problem != "" then IO.stderrText "check_formal: {problem}\n" else Ok Unit;
   Script.exit (if problem == "" then 0 else 1).
