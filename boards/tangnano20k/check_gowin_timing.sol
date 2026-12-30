# Intent: require the requested clock and passing setup, hold and minimum pulse width in a
# Gowin timing report. It replaces check_gowin_timing.py with the same command line, the
# same one-line verdict and the same exit statuses (0 pass, 2 fail or unusable report), so
# the build scripts and the preset manifest can keep refusing an image that missed timing.
# It does not certify I/O constraint completeness or routed path coverage.
#
#   sol boards/tangnano20k/check_gowin_timing.sol REPORT --freq-mhz F [--memory-freq-mhz F]
#
# Frequencies are plain decimals (72, 40.5). The Python script also took forms such as
# 7.2e1; this one refuses them, like "nan" and "inf", with status 2.
L = use "std/list".
Str = use "std/string".

usage = "usage: check_gowin_timing.sol [-h] --freq-mhz FREQ_MHZ [--memory-freq-mhz MEMORY_FREQ_MHZ] report".

# --- floats as Python read and printed them ---
isDigit c = c >= 48 and c <= 57.
codes text = List.map (fn i -> String.at text i) (List.range 0 (String.len text - 1)).

# A plain decimal ("12", "-0.25", "3.", ".5"): digits with at most one dot.
plain text =
  body = if String.startsWith "-" text or String.startsWith "+" text then String.slice text 1 (String.len text) else text;
  cs = codes body;
  List.any isDigit cs and List.all (fn c -> isDigit c or c == 46) cs and List.len (List.filter (fn c -> c == 46) cs) <= 1 and String.len (String.replace "." "" body) <= 15.

# The nearest float to a plain decimal: digits / 10^places is exact enough for 15 digits.
float : String -> F64 .
float text =
  negative = String.startsWith "-" text;
  body = if negative or String.startsWith "+" text then String.slice text 1 (String.len text) else text;
  dot = String.indexOf "." body;
  digits = String.replace "." "" body;
  shift = if dot < 0 then 0 else String.len body - dot - 1;
  value = F64.ofInt (List.fold (fn acc c -> acc * 10 + c - 48) 0 (codes digits)) / F64.ofInt (Int.pow 10 shift);
  if negative then value * (0.0 - 1.0) else value.

negative : F64 -> Bool .
negative x = Num.bits x < 0.

# The exact value of |x| as mantissa * 2^power.
mantissa : F64 -> Int .
mantissa x = (
  bits = Num.bits (if x < 0.0 then 0.0 - x else x);
  low = bits % 4503599627370496;
  if (bits / 4503599627370496) % 2048 == 0 then low else low + 4503599627370496).
power : F64 -> Int .
power x = (
  field = (Num.bits (if x < 0.0 then 0.0 - x else x) / 4503599627370496) % 2048;
  if field == 0 then (-1074) else field - 1075).

# |x| * 10^places as a whole number, rounding the exact value, halves to even. places may
# be negative.
scaled : Int -> F64 -> Int .
scaled places x =
  top = mantissa x * (if places > 0 then Int.pow 10 places else 1) * (if power x > 0 then Int.pow 2 (power x) else 1);
  bottom = (if places < 0 then Int.pow 10 (0 - places) else 1) * (if power x < 0 then Int.pow 2 (0 - power x) else 1);
  q = top / bottom;
  r = top % bottom;
  if 2 * r > bottom or (2 * r == bottom and q % 2 == 1) then q + 1 else q.

# Python's "{x:.3f}".
fixed : Int -> F64 -> String .
fixed places x =
  n = scaled places x;
  decimals = "{n % Int.pow 10 places}";
  "{if negative x then "-" else ""}{n / Int.pow 10 places}.{String.repeat (places - String.len decimals) "0"}{decimals}".

withoutZeros text = (
  kept = List.fold (fn most i -> if String.at text i != 48 and i + 1 > most then i + 1 else most) 0 (List.range 0 (String.len text - 1));
  String.slice text 0 kept).

# Python's "{x:g}" of a positive float: six significant digits, trailing zeros dropped.
general : F64 -> String .
general x =
  # the decimal exponent of the first digit, found on the exact value
  atLeast = (fn e -> if e >= 0 then mantissa x * (if power x > 0 then Int.pow 2 (power x) else 1) >= Int.pow 10 e * (if power x < 0 then Int.pow 2 (0 - power x) else 1)
                     else mantissa x * Int.pow 10 (0 - e) * (if power x > 0 then Int.pow 2 (power x) else 1) >= (if power x < 0 then Int.pow 2 (0 - power x) else 1));
  first = List.fold (fn found e -> if atLeast e then e else found) (-400) (List.range (-399) 310);
  rough = scaled (5 - first) x;
  exponent = if rough >= 1000000 then first + 1 else first;
  digits = "{if rough >= 1000000 then rough / 10 else rough}";
  if exponent < (-4) or exponent >= 6 then (
    rest = withoutZeros (String.slice digits 1 6);
    shown = if exponent < 0 then 0 - exponent else exponent;
    "{String.slice digits 0 1}{if rest == "" then "" else "."}{rest}e{if exponent < 0 then "-" else "+"}{if shown < 10 then "0" else ""}{shown}")
  else if exponent >= 0 then (
    rest = withoutZeros (String.slice digits (exponent + 1) 6);
    "{String.slice digits 0 (exponent + 1)}{if rest == "" then "" else "."}{rest}")
  else "0.{String.repeat (0 - exponent - 1) "0"}{withoutZeros digits}".

# --- the report ---
# A token of digits and dots, as the report writes frequencies and counts.
numeric text = text != "" and List.all (fn c -> isDigit c or c == 46) (codes text).
signed text = numeric (if String.startsWith "-" text then String.slice text 1 (String.len text) else text).
whole text = text != "" and List.all isDigit (codes text).

# The report is read as lines. Cutting the tail of a report out after each marker, or
# searching it from a position, cost about half a second and tens of megabytes each time
# on the 9 MB reports, so nothing below handles more than a line at once.

# Where a run of characters that pass the test ends, starting at a position. Its cost is
# the length of the run.
runEnd : (fuel : Int | measure fuel) -> (Int -> Bool) -> String -> Int -> Int .
runEnd fuel test text i | fuel <= 0 = i.
runEnd fuel test text i =
  if i < String.len text and test (String.at text i) then runEnd (fuel - 1) test text (i + 1) else i.

# The longest leading run of characters that pass the test.
leading test text = String.slice text 0 (runEnd (String.len text) test text 0).

isSpace c = c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12.
trimLeft text = String.slice text (runEnd (String.len text) isSpace text 0) (String.len text).
blank text = trimLeft text == "".

# What follows each occurrence of a marker, in order: the rest of its line, then the lines
# below it. Rows come numbered from 0.
following marker rows numbered = L.concatMap (fn (k, line) ->
    parts = List.drop 1 (Str.split marker line);
    List.map (fn (j, part) -> if j == List.len parts - 1 then part :: List.drop (k + 1) rows else [part]) (L.indexed parts))
  (List.filter (fn (_, line) -> String.contains marker line) numbered).

# The next text after white space of any kind, line ends included, and what follows it.
nextText pieces = case L.dropWhile blank pieces of
    piece :: rest -> (trimLeft piece, rest)
  | [] -> ("", []).

# "  1   clk_core   216.000(MHz)   648.828(MHz) ...": the constraint and the achieved Fmax.
clockLine line = case String.words line of
    index :: name :: asked :: got :: _ ->
      if whole index and name == "clk_core" and String.endsWith "(MHz)" asked and numeric (String.slice asked 0 (String.len asked - 5)) and numeric (leading (fn c -> isDigit c or c == 46) got) and String.startsWith "(MHz)" (String.slice got (String.len (leading (fn c -> isDigit c or c == 46) got)) (String.len got))
      then [(String.slice asked 0 (String.len asked - 5), leading (fn c -> isDigit c or c == 46) got)] else []
  | _ -> [].

# "  3   clk_memory   Generated   18.519   54.000MHz ...": a declared clock's frequency.
declared name line = case String.words line of
    index :: own :: kind :: period :: frequency :: _ ->
      if whole index and own == name and kind == "Generated" and numeric period and String.contains "MHz" frequency and numeric (leading (fn c -> isDigit c or c == 46) frequency) and String.startsWith "MHz" (String.slice frequency (String.len (leading (fn c -> isDigit c or c == 46) frequency)) (String.len frequency))
      then [leading (fn c -> isDigit c or c == 46) frequency] else []
  | _ -> [].

# The setup paths table: the lines from its report command to the hold paths table, and
# the start of the line that names the hold paths table.
setupPaths rows numbered = case L.concatMap (fn pieces -> case nextText pieces of (text, rest) ->
      if String.startsWith "<Report Command>:" text then (
        body = String.slice text 17 (String.len text) :: rest;
        before = L.takeWhile (fn line -> not (String.contains "3.1.2 Hold Paths Table" line)) body;
        case List.drop (List.len before) body of
            closing :: _ -> [(before, String.slice closing 0 (String.indexOf "3.1.2 Hold Paths Table" closing))]
          | [] -> [])
      else []) (following "3.1.1 Setup Paths Table" rows numbered) of
    table :: _ -> [table]
  | [] -> [].

# The slack of path 1 in the table: a line "  1   -0.123   ...". White space must follow
# the slack, which a line end is; the last piece of the table has no line end.
worstSlack table = case table of (whole, partial) -> List.concat [
  L.concatMap (fn line -> case String.words line of
      "1" :: slack :: _ -> if signed slack then [slack] else []
    | _ -> []) (List.filter (fn line -> String.startsWith "1" (trimLeft line)) whole),
  case String.words partial of
      "1" :: slack :: more -> if signed slack and (more != [] or not (String.endsWith slack partial)) then [slack] else []
    | _ -> []].

# "MPW Summary: Slack: 2.250": each minimum pulse width slack, with white space of any kind
# between the parts.
pulseSlacks rows numbered = L.concatMap (fn pieces -> case nextText pieces of (text, rest) ->
    if String.startsWith "Slack:" text then (case nextText (String.slice text 6 (String.len text) :: rest) of (value, _) ->
      sign = if String.startsWith "-" value then "-" else "";
      number = leading (fn c -> isDigit c or c == 46) (String.slice value (String.len sign) (String.len value));
      if number == "" then [] else ["{sign}{number}"])
    else []) (following "MPW Summary:" rows numbered).

# The first count written straight after a marker.
countAfter marker rows numbered = case L.concatMap (fn pieces -> case pieces of
      piece :: _ -> (digits = leading isDigit piece; if digits == "" then [] else [digits])
    | [] -> []) (following marker rows numbered) of
    n :: _ -> [n]
  | [] -> [].

# --- the verdict ---
refuse message = _ = IO.stderrText "{usage}\ncheck_gowin_timing.sol: error: {message}\n"; 2.

usable text = plain text and float text > 0.0.

verdict path freq memory =
  report = readPath path;
  # Only the rows of the clock tables are split into words: a report has over a hundred
  # thousand lines, and splitting them all took 40 seconds and several gigabytes on the
  # largest ones.
  rows = String.lines report;
  generated = List.filter (fn line -> String.contains "Generated" line) rows;
  clock = L.concatMap clockLine (List.filter (fn line -> String.contains "clk_core" line and String.contains "(MHz)" line) rows);
  numbered = L.indexed rows;
  setup = countAfter "<Numbers of Setup Violated Endpoints>:" rows numbered;
  hold = countAfter "<Numbers of Hold Violated Endpoints>:" rows numbered;
  slack = L.concatMap worstSlack (setupPaths rows numbered);
  pulses = pulseSlacks rows numbered;
  case (clock, setup, hold, slack) of
      ((asked, got) :: _, setupCount :: _, holdCount :: _, worst :: _) ->
        if pulses == [] then refuse "missing minimum pulse width details in vendor report"
        else if not (plain asked) or (if float asked > float freq then float asked - float freq else float freq - float asked) > 0.001 then refuse "expected {general (float freq)} MHz, report constrains {asked} MHz"
        else if memory != "" and not (usable memory) then refuse "memory frequency must be finite and positive"
        else (
          missing = List.filter (fn name -> case L.concatMap (declared name) generated of
              configured :: _ -> not (plain configured) or (if float configured > float memory then float configured - float memory else float memory - float configured) > 0.001
            | [] -> True) (if memory == "" then [] else ["clk_memory", "clk_sdram"]);
          case missing of
              name :: _ -> refuse "expected an explicit {general (float memory)} MHz {name}"
            | [] -> (
                _ = if List.all plain (List.concat [[worst], pulses]) then Unit else error "a slack in {path} is not a number";
                pulse = List.fold (fn least p -> if float p < least then float p else least) (float (case pulses of p :: _ -> p | [] -> "0")) pulses;
                passed = float setupCount == 0.0 and float holdCount == 0.0 and float worst >= 0.0 and pulse >= 0.0;
                _ = print "{if passed then "PASS" else "FAIL"}: STA under supplied constraints (SDRAM I/O signoff unverified); {general (float freq)} MHz constraint, {got} MHz Fmax, {worst} ns worst setup slack; {setupCount} setup / {holdCount} hold violating endpoints; {fixed 3 pulse} ns minimum pulse width slack";
                if passed then 0 else 2))
    | _ -> refuse "missing core frequency, endpoint counts or setup paths in vendor report".

# The arguments: one report, --freq-mhz and optionally --memory-freq-mhz, each as
# "--name value" or "--name=value", in any order.
Asked = Type (Asked (List String) (List String) (List String) String).

sort given = List.fold (fn state word -> case state of Asked reports freqs memories waiting ->
    if waiting == "--freq-mhz" then Asked reports (List.concat [freqs, [word]]) memories ""
    else if waiting == "--memory-freq-mhz" then Asked reports freqs (List.concat [memories, [word]]) ""
    else if word == "--freq-mhz" or word == "--memory-freq-mhz" then Asked reports freqs memories word
    else if String.startsWith "--freq-mhz=" word then Asked reports (List.concat [freqs, [String.slice word 11 (String.len word)]]) memories ""
    else if String.startsWith "--memory-freq-mhz=" word then Asked reports freqs (List.concat [memories, [String.slice word 18 (String.len word)]]) ""
    else if String.startsWith "--" word then Asked reports freqs memories "?{word}"
    else Asked (List.concat [reports, [word]]) freqs memories "") (Asked [] [] [] "") given.

last xs = case L.reverse xs of x :: _ -> x | [] -> "".
special text = (t = String.replace "+" "" (String.replace "-" "" text); List.any (fn s -> s == t) ["nan", "NaN", "NAN", "inf", "Inf", "INF", "infinity", "Infinity", "INFINITY"]).

decide given = case sort given of Asked reports freqs memories waiting ->
  if String.startsWith "?" waiting then refuse "unrecognized arguments: {String.slice waiting 1 (String.len waiting)}"
  else if waiting != "" then refuse "argument {waiting}: expected one argument"
  else if List.len reports != 1 then refuse (if reports == [] then "the following arguments are required: report" else "unrecognized arguments: {String.join " " (List.drop 1 reports)}")
  else if freqs == [] then refuse "the following arguments are required: --freq-mhz"
  else if not (plain (last freqs)) and not (special (last freqs)) then refuse "argument --freq-mhz: invalid float value: '{last freqs}'"
  else if memories != [] and not (plain (last memories)) and not (special (last memories)) then refuse "argument --memory-freq-mhz: invalid float value: '{last memories}'"
  else if not (usable (last freqs)) then refuse "frequency must be finite and positive"
  else verdict (last reports) (last freqs) (last memories).

>! Script.exit (decide (args Unit)).
