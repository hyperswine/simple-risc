# Intent: root causes of a path census (path_census.py --json): failing endpoints per cause
# at 96, 84 and 72 MHz, and the Fmax left as causes are removed in order. It replaces
# census_causes.py and prints the same table. The estimate ignores re-placement and sees
# only the paths the report lists. A wrong grouping or threshold here would misdirect the
# timing work that docs/2026-10-31-PATH-CENSUS.md plans from this table.
#
#   sol boards/tangnano20k/sdram/census_causes.sol CENSUS.json
J = use "std/jsondoc".
L = use "std/list".
Ord = use "std/order".

# --- numbers as the Python script computed and printed them ---
# A JSON number as a float. The census holds short decimals, for which digits / 10^places
# is the nearest float, as Python's own reading gives.
decimal : String -> F64 .
decimal text =
  negative = String.startsWith "-" text;
  body = if negative then String.slice text 1 (String.len text) else text;
  dot = String.indexOf "." body;
  digits = if dot < 0 then body else "{String.slice body 0 dot}{String.slice body (dot + 1) (String.len body)}";
  shift = if dot < 0 then 0 else String.len body - dot - 1;
  codes = List.map (fn i -> String.at digits i) (List.range 0 (String.len digits - 1));
  _ = if digits == "" or String.len digits > 15 or List.any (fn c -> c < 48 or c > 57) codes then error "not a short decimal number: '{text}'" else Unit;
  value = F64.ofInt (List.fold (fn acc c -> acc * 10 + c - 48) 0 codes) / F64.ofInt (Int.pow 10 shift);
  if negative then 0.0 - value else value.

number : J.Json -> F64 .
number j = case j of J.JNum n -> F64.ofInt n | J.JReal text -> decimal text | _ -> error "not a number: {J.render j}".

# |x| times 10^places as a whole number, rounding the exact binary value, halves to even:
# what Python's "{x:.3f}" does.
scaled : Int -> F64 -> Int .
scaled places x =
  bits = Num.bits (if x < 0.0 then 0.0 - x else x);
  field = (bits / 4503599627370496) % 2048;
  low = bits % 4503599627370496;
  mantissa = if field == 0 then low else low + 4503599627370496;
  power = if field == 0 then (-1074) else field - 1075;
  n = mantissa * Int.pow 10 places;
  if power >= 0 then n * Int.pow 2 power else (
    d = Int.pow 2 (0 - power);
    q = n / d;
    r = n % d;
    if 2 * r > d or (2 * r == d and q % 2 == 1) then q + 1 else q).

fixed : Int -> F64 -> String .
fixed places x =
  n = scaled places x;
  decimals = "{n % Int.pow 10 places}";
  "{if x < 0.0 then "-" else ""}{n / Int.pow 10 places}.{String.repeat (places - String.len decimals) "0"}{decimals}".

right width text = "{String.repeat (width - String.len text) " "}{text}".
left width text = "{text}{String.repeat (width - String.len text) " "}".

# --- the census ---
# One reported path: its cause, its slack and the endpoint it arrives at.
Path = Type (Path String F64 String).

textAt key p = case J.get key p of Ok (J.JStr t) -> t | _ -> error "a path without '{key}': {J.render p}".

cause p =
  from = textAt "from" p;
  fromStage = textAt "from_stage" p;
  toStage = textAt "to_stage" p;
  among = (fn x xs -> List.any (fn y -> y == x) xs);
  if String.contains "machine_0_2076_" from then "hold enable via cpuInRom (Ctrl-C break)"
  else if String.contains "machine_0_11015_" from then "cpuFast fast/slow select"
  else if String.startsWith "core/machine_0_" from then "other machine state (phase, interrupt, muldiv)"
  else if fromStage == "cache" or toStage == "cache" or toStage == "mem" then "cache"
  else if among toStage ["fetch", "btb", "A", "F"] or among fromStage ["fetch", "btb", "A"] then "front end (fetch, BTB, A, F)"
  else if String.startsWith "M." (textAt "to_field" p) or toStage == "M" then "into M"
  else if among toStage ["E1", "E2", "D"] or among fromStage ["D", "E1", "E2"] then "decode/execute"
  else "other: {textAt "structure" p}".

slackOf p = case p of Path _ s _ -> s.
causeOf p = case p of Path c _ _ -> c.
endOf p = case p of Path _ _ e -> e.

worst : List Path -> F64 .
worst ps = case ps of
    first :: rest -> List.fold (fn least p -> if slackOf p < least then slackOf p else least) (slackOf first) rest
  | [] -> error "worst of no paths".

compare : F64 -> F64 -> Ord.Ordering .
compare a b = if a < b then Ord.Less else if a == b then Ord.Equal else Ord.Greater.

period : F64 .
period = 10.4167.
fmax : F64 -> String .
fmax w = right 6 (fixed 1 (1000.0 / (period - w))).

# Distinct endpoints among the paths with less slack than the threshold.
failing : F64 -> List Path -> Int .
failing threshold ps = List.len (L.unique (List.map endOf (List.filter (fn p -> slackOf p < threshold) ps))).

report paths =
  # causes in the order they first appear, then by their worst slack (a stable sort, as Python's)
  groups = List.map (fn c -> (c, List.filter (fn p -> causeOf p == c) paths)) (L.unique (List.map causeOf paths));
  order = L.sortWith (fn a b -> case a of (_, xs) -> (case b of (_, ys) -> compare (worst xs) (worst ys))) groups;
  _ = print "{left 48 "cause"} {right 7 "fail@96"} {right 7 "fail@84"} {right 7 "fail@72"} {right 7 "worst"} {right 6 "Fmax"}";
  _ = List.map (fn g -> case g of (name, xs) ->
      print "{left 48 name} {right 7 "{failing 0.0 xs}"} {right 7 "{failing (period - 1000.0 / 84.0) xs}"} {right 7 "{failing (period - 1000.0 / 72.0) xs}"} {right 7 (fixed 3 (worst xs))} {fmax (worst xs)}")
    order;
  _ = print "\nremoving causes in order (estimate, no re-placement):";
  # each line shows what is left after the causes up to and including this one are gone;
  # the listing stops at the first cause whose removal leaves nothing
  steps = List.map (fn e -> case e of (i, (name, _)) -> (name, L.concatMap (fn g -> case g of (_, xs) -> xs) (List.drop (i + 1) order))) (L.indexed order);
  shownSteps = L.takeWhile (fn s -> case s of (_, rest) -> rest != []) steps;
  _ = List.map (fn s -> case s of (name, rest) -> print "  without {left 46 name} -> worst {right 7 (fixed 3 (worst rest))}  Fmax {fmax (worst rest)}") shownSteps;
  case List.drop (List.len shownSteps) steps of
      (name, _) :: _ -> print "  without {left 46 name} -> no reported path left"
    | [] -> Unit.

> case args Unit of
    [file] -> (
      doc = (case J.parse (readPath file) of Ok d -> d | Err why -> error "{file}: {why}");
      detail = (case J.get "detail" doc of Ok (J.JArr ps) -> ps | _ -> error "{file}: no 'detail' list");
      report (List.map (fn p -> Path (cause p) (case J.get "slack" p of Ok s -> number s | Err _ -> error "a path without 'slack'") (textAt "to" p)) detail))
  | _ -> error "usage: sol boards/tangnano20k/sdram/census_causes.sol CENSUS.json".
