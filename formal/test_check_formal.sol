# Intent: tests of the formal gate: it must attribute every result to its own search and
# reject swapped controls. Run from the repository root:
#
#   sol formal/test_check_formal.sol
#
# What each catches:
#   missing Maude      a run that cannot start leaving an earlier "complete": true in place
#   swapped outcomes   a gate that counts solutions per file: a safe search that finds a
#                      state and a mutant that finds none have the same totals
#   missing/reordered  a search left out, out of order, echoed twice, without a result, or
#                      a Maude warning passed over
#   witness            a progress check that passes when nothing is reachable
#   real model, swapped   the good transaction and its negative control exchanged in
#                      cache_coherence.maude must fail the gate and keep the log
#   wrong victim       an eviction that takes the most recently used way
#   refill completion  the original bug: a refill that never completes
# The last three need Maude and are skipped, by name, without it.
G = use "formal_gate".
C = use "../boards/tangnano20k/sdram/checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Test = use "std/test".

search name result = "search in TEST : {name} =>* S such that bad(S) .\n{result}\nstates: 2\n".
none = "No solution.".
some = "Solution 1 (state 1)".
pair = [("good", "safe"), ("bad", "counterexample")].
good = search "good" none.
bad = search "bad" some.
progress = [("progress", "witness"), ("stuck", "unreachable")].

refused fragment result = case result of Err why -> String.contains fragment why | Ok _ -> False.
count result = case result of Ok checks -> List.len checks | Err _ -> 0 - 1.

# The first place `old` stands in `text`, replaced.
replaceFirst old new text = case Str.split old text of
    first :: rest -> if rest == [] then text else first + new + String.join old rest
  | [] -> text.
definitions text = case Str.split "endm" text of first :: _ -> first + "endm\n" | [] -> text.

# A file another program wrote during this run, read as it is now.
slurp path = C.must ["cat", path] 0.

field name path = case J.parse (slurp path) of
    Ok doc -> (case J.get name doc of Ok value -> J.render value | Err _ -> "absent")
  | Err why -> why.

# Maude on a model text: its output when it exits 0.
maude temp name text =
  _ = writeNow "{temp}/{name}" text;
  case C.run ["maude", "-no-banner", "{temp}/{name}"] 30000 of (status, out, err) -> if status == 0 then out + err else "maude exited {status}: {err}".

>! temp = String.trim (C.must ["mktemp", "-d"] 0);
   sol = String.trim (C.must ["sh", "-c", "command -v sol"] 0);
   hasMaude = case Proc.runNow (ProcessSpec ["maude", "--version"] "" [] "" 10000) of Ok _ -> True | Err _ -> False;
   skipped = fn name -> Test.that "{name} (skipped: Maude required)" True;

   # no Maude on the path: the run must fail and overwrite the earlier success
   _ = C.folder "{temp}/nomaude";
   _ = writeNow "{temp}/nomaude/results.json" "\{\"complete\": true}";
   bare = case Proc.runNow (ProcessSpec [sol, "formal/check_formal.sol", "--out", "{temp}/nomaude"] "" [("PATH", "")] "" 10000) of
       Ok (ProcessResult status _ _) -> status | Err _ -> 0 - 1;

   coherence = readPath "formal/cache_coherence.maude";
   swapped = replaceFirst "w0, update, SWAP) ." "w0, update, badWay1) ."
     (replaceFirst "w0, update, badWay1) ." "w0, update, good) ." (replaceFirst "w0, update, good) ." "w0, update, SWAP) ." coherence));
   _ = C.folder "{temp}/swapped/results";
   _ = writeNow "{temp}/swapped/cache_coherence.maude" swapped;
   _ = writeNow "{temp}/swapped/results/results.json" "\{\"complete\": true}";
   swappedStatus = if not hasMaude then 0 else (case C.run ["sol", "formal/check_formal.sol", "--dir", "{temp}/swapped", "--models", "cache_coherence.maude", "--out", "{temp}/swapped/results"] 60000 of (status, _, _) -> status);

   victim = definitions coherence;
   victimOut = if not hasMaude then "" else maude temp "wrong-victim.maude"
     (String.replace "else if R == w0 then" "else if R == w1 then" victim + "search [1,1] in CACHE-COHERENCE : initialEviction0 =>* S:State such that evictedWay1(S:State) .\n");
   cycle = definitions (readPath "formal/cache_cycle.maude");
   refill = "if F == stuckFill then rd(T,false,W) else rd(T,true,W) fi";
   stuckOut = if not hasMaude then "" else maude temp "stuck.maude"
     (String.replace refill "rd(T,false,W)" cycle + "search [1,12] in CACHE-CYCLE : initialRead =>* S:State such that readCompleted(S:State) .\n");

   outcomes = List.concat [[
     Test.that "missing Maude: the run fails" (bare != 0),
     Test.equal "missing Maude: an earlier success is overwritten" "false" (field "complete" "{temp}/nomaude/results.json"),
     Test.that "missing Maude: the report says why" (String.contains "Maude is required" (field "error" "{temp}/nomaude/results.json")),

     Test.equal "outcomes: both searches as expected" 2 (count (G.validateSearches (good + bad) pair)),
     Test.that "outcomes: swapped results with the same totals are refused by name"
       (refused "good: expected safe" (G.validateSearches (search "good" some + search "bad" none) pair)),

     Test.that "searches: one missing" (refused "expected 2 searches, got 1" (G.validateSearches good pair)),
     Test.that "searches: out of order" (refused "missing or reordered" (G.validateSearches (bad + good) pair)),
     Test.that "searches: a Maude warning" (refused "warning or error" (G.validateSearches (good + bad + "\nWarning: parse failure") pair)),
     Test.that "searches: one without a result" (refused "missing or ambiguous" (G.validateSearches (good + search "bad" "") pair)),
     Test.that "searches: one echoed twice" (refused "expected 2 searches, got 3" (G.validateSearches (good + bad + bad) pair)),
     Test.that "searches: 'forewarning:' inside a word is not a warning" (count (G.validateSearches (good + bad + "\nforewarning: none") pair) == 2),

     Test.equal "witness: progress found and its mutant unreachable" 2 (count (G.validateSearches (search "progress" some + search "stuck" none) progress)),
     Test.that "witness: no progress is refused" (refused "expected witness" (G.validateSearches (search "progress" none + search "stuck" none) progress))],

     if not hasMaude then [skipped "real model, swapped", skipped "wrong victim", skipped "refill completion"] else [
       Test.that "real model, swapped: the edit applied" (swapped != coherence),
       Test.that "real model, swapped: the gate fails" (swappedStatus != 0),
       Test.equal "real model, swapped: an earlier success is overwritten" "false" (field "complete" "{temp}/swapped/results/results.json"),
       Test.that "real model, swapped: the report names the search" (String.contains "initialUpdate: expected safe" (field "error" "{temp}/swapped/results/results.json")),
       Test.that "real model, swapped: the log keeps the counterexample" (String.contains "Solution 1" (slurp "{temp}/swapped/results/cache_coherence.maude.log")),

       Test.equal "wrong victim: the model has the one line the mutant changes" 1 (Str.count "else if R == w0 then" victim),
       Test.that "wrong victim: evicting the most recently used way fails the witness"
         (refused "initialEviction0: expected witness" (G.validateSearches victimOut [("initialEviction0", "witness")])),

       Test.that "refill completion: the model has the line the mutant changes" (String.contains refill cycle),
       Test.that "refill completion: a refill that never completes fails the witness"
         (refused "initialRead: expected witness" (G.validateSearches stuckOut [("initialRead", "witness")]))]];
   _ = C.must ["rm", "-rf", temp] 0;
   Script.exit (Test.run outcomes).
