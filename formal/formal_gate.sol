# Intent: what the formal gate knows, as a library for check_formal.sol and its tests: which
# Maude searches each model file must hold and what each must find, and the reading of
# Maude's output that holds every search to its own expected result.
#
# Outcomes belong to individual initial states, never to counts over a file. A search that
# must find nothing is 'safe'; its mutant, which must find a state, is 'counterexample'.
# 'witness' checks progress or eviction that is not vacuous; 'unreachable' is its mutant.
L = use "std/list".
Str = use "std/string".

cases = [
  ("cache_coherence.maude", [("initialUpdate", "safe"), ("initialInvalidate", "safe"), ("initialBroken", "counterexample"),
    ("initialEviction0", "witness"), ("initialEviction1", "witness")]),
  ("cache_cycle.maude", [("initialUpdate", "safe"), ("initialInvalidate", "safe"),
    ("initialBadWay1", "counterexample"), ("initialNoDrain", "counterexample"),
    ("initialRead", "witness"), ("initialStuck", "unreachable"),
    ("initialEviction0", "witness"), ("initialEviction1", "witness")]),
  ("instruction_fence.maude", [("initialGood", "safe"), ("initialNoFlush", "counterexample")]),
  ("branch_prediction.maude", [("initialCorrect", "safe"), ("initialWrong", "safe"),
    ("initialNoFlush", "counterexample"), ("initialBubbleFault", "counterexample")]),
  ("btb_storage.maude", [("initialGood", "safe"), ("initialNoBypass", "counterexample"),
    ("initialNoCommit", "counterexample"), ("initialGood", "witness"), ("initialNoHold", "unreachable")]),
  ("fqueue_storage.maude", [("initialGood", "safe"), ("initialWrongSlot", "counterexample"),
    ("initialNoCommit", "counterexample"), ("initialGood", "witness"), ("initialNoHold", "unreachable")])].

expectedOf file = case List.filter (fn entry -> case entry of (name, _) -> name == file) cases of
    (_, expected) :: _ -> Some expected
  | [] -> None.

wordCode code = (code >= 48 and code <= 57) or (code >= 65 and code <= 90) or (code >= 97 and code <= 122) or code == 95.
digitCode code = code >= 48 and code <= 57.
allDigits text = String.len text > 0 and List.all (fn i -> digitCode (String.at text i)) (L.takeWhile (fn i -> i < String.len text) (List.range 0 (String.len text))).

# Whether `word` stands in the lower-cased text as a word of its own start (not the tail of
# a longer word), which is how Maude writes "Warning:" and "Error:".
saysWord word lower = case L.reverse (Str.split word lower) of
    [] -> False
  | _ :: before -> List.any (fn piece -> String.len piece == 0 or not (wordCode (String.at piece (String.len piece - 1)))) before.

# A line that opens a search block: "search" as a whole word at the line's start.
opens line = String.startsWith "search" line and (String.len line == 6 or not (wordCode (String.at line 6))).

# The output cut into one block of lines per echoed search, in order.
blocks output = case List.fold (fn state line -> case state of (open, current, done) ->
      if opens line then (True, [String.slice line 6 (String.len line)], if open then L.reverse current :: done else done)
      else if open then (True, line :: current, done) else (False, current, done)) (False, [], []) (String.lines output) of
  (open, current, done) -> L.reverse (if open then L.reverse current :: done else done).

squeezed text = String.join "" (String.words text).
solved line = String.startsWith "Solution 1 (state " line and (
  rest = String.slice line 18 (String.len line);
  close = String.indexOf ")" rest;
  close > 0 and allDigits (String.slice rest 0 close)).
statesOf lines = case List.filter (fn line -> String.startsWith "states: " line) lines of
    [] -> None
  | line :: _ -> (digits = String.join "" (L.takeWhile (fn c -> allDigits c) (List.map (fn i -> String.slice line i (i + 1)) (L.takeWhile (fn i -> i < String.len line) (List.range 8 (String.len line)))));
                  if digits == "" then None else Try.parseInt digits |> okOrNone).
okOrNone result = case result of Ok n -> Some n | Err _ -> None.

# One block against the search it must be: Ok (name, outcome, states) or what is wrong.
judged lines pair = case pair of (name, outcome) ->
  (noSolution = List.any (fn line -> line == "No solution.") lines;
   hasSolution = List.any solved lines;
   needSolution = outcome == "witness" or outcome == "counterexample";
   if not (String.contains ":{name}=>" (squeezed (String.join " " lines))) then Err "{name}: missing or reordered search"
   else if noSolution == hasSolution then Err "{name}: missing or ambiguous search result"
   else if hasSolution != needSolution then Err "{name}: expected {outcome}, got {if hasSolution then "solution" else "no solution"}"
   else Ok (name, outcome, statesOf lines)).

# Every echoed search must be the expected one, in source order, with its own result.
# Answers the checks as (name, outcome, states), or the first thing wrong.
validateSearches output expected =
  lower = String.lower output;
  found = blocks output;
  if saysWord "warning:" lower or saysWord "error:" lower or saysWord "error is:" lower then Err "Maude reported a warning or error"
  else if List.len found != List.len expected then Err "expected {List.len expected} searches, got {List.len found}"
  else List.fold (fn state pair -> case state of
        Err why -> Err why
      | Ok checks -> (case pair of (lines, want) -> (case judged lines want of Ok check -> Ok (check :: checks) | Err why -> Err why)))
    (Ok []) (L.zip found expected) |> inOrder.
inOrder result = case result of Ok checks -> Ok (L.reverse checks) | Err why -> Err why.
