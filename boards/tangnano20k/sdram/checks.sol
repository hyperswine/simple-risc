# Intent: what the RTL and ROM check scripts share (check_*.sol here and in ../bootrom):
# running a tool and reading its exit status, the single edits they make to simulation
# copies of the RTL, SHA-256 of a text, and results files written as Python's
# json.dumps(indent=2) wrote them, so a results.json reads the same as before the port.
#
# The scripts run from the repository root and name files from there.
L = use "std/list".
Str = use "std/string".
J = use "std/jsondoc".

# A tool's exit status, standard output and standard error. `limit` is in milliseconds;
# 0 is no limit. A tool that cannot start, or runs past its limit, ends the run.
run argv limit = case Proc.runNow (ProcessSpec argv "" [] "" limit) of
    Ok (ProcessResult code out err) -> (code, out, err)
  | Err why -> error "{String.join " " argv}: {why}".

# The same for a tool that must succeed: its standard output.
must argv limit = case run argv limit of (code, out, err) ->
  if code == 0 then out else error "{String.join " " argv}: exit {code}\n{out}{err}".

need ok what = if ok then Unit else error what.

# A tool's output passed on as it came, with no line end added.
echo text = IO.stdoutText text.

folder path = _ = must ["mkdir", "-p", path] 0; Unit.

# The one place a text holds `old`, replaced. More or fewer places means the RTL moved on
# and the edit needs a review, so it ends the run.
replaceOnce old new text =
  if Str.count old text == 1 then String.replace old new text
  else error "expected exactly one place to edit, found {Str.count old text}: {old}".

only old text what = if Str.count old text == 1 then Unit else error what.

digest text = Hex.encode (Sha256.bytes (unwrap (Utf8.encode text))).

# The directory given with --out, or the usual one.
outDir given usual = case given of
    [] -> usual
  | ["--out", path] -> path
  | [one] -> if String.startsWith "--out=" one then String.slice one 6 (String.len one) else error "usage: [--out DIRECTORY]"
  | _ -> error "usage: [--out DIRECTORY]".

# --- results files ---
hexDigit n = String.slice "0123456789abcdef" n (n + 1).
hex4 n = String.join "" (List.map (fn k -> hexDigit ((n / (16 ^ k)) % 16)) [3, 2, 1, 0]).

# One character of a JSON string as Python writes it: ASCII only, short escapes where JSON
# has them, \u for the rest, a surrogate pair above the basic plane.
escaped n =
  if n == 34 then "\\\"" else if n == 92 then "\\\\"
  else if n == 10 then "\\n" else if n == 13 then "\\r" else if n == 9 then "\\t"
  else if n == 8 then "\\b" else if n == 12 then "\\f"
  else if n < 32 or (n >= 128 and n < 65536) then "\\u{hex4 n}"
  else if n >= 65536 then "\\u{hex4 (55296 + (n - 65536) / 1024)}\\u{hex4 (56320 + (n - 65536) % 1024)}"
  else Str.fromCodes [n].

# The characters of a UTF-8 text as code points.
points text = case List.fold (fn state i -> case state of (left, value, found) ->
      (b = String.at text i;
       if left == 0 then (
         if b < 128 then (0, 0, b :: found)
         else if b >= 240 then (3, b - 240, found)
         else if b >= 224 then (2, b - 224, found)
         else (1, b - 192, found))
       else if left == 1 then (0, 0, (value * 64 + b - 128) :: found)
       else (left - 1, value * 64 + b - 128, found))) (0, 0, []) (List.range 0 (String.len text - 1)) of
  (_, _, found) -> L.reverse found.

text value = "\"{String.join "" (List.map escaped (points value))}\"".
truth value = if value then "true" else "false".
number value = "{value}".

# An object or a list, laid out as json.dumps(indent=2) does. `depth` is how deep the
# opening bracket sits; each member is already rendered at depth + 1.
pad depth = String.repeat (2 * depth) " ".
object depth fields =
  "\{\n{String.join ",\n" (List.map (fn (name, value) -> "{pad (depth + 1)}\"{name}\": {value}") fields)}\n{pad depth}}".
array depth items =
  if items == [] then "[]"
  else "[\n{String.join ",\n" (List.map (fn item -> "{pad (depth + 1)}{item}") items)}\n{pad depth}]".

# --- floats as Python writes them ---
# A finite float as the exact fraction it is: (negative, numerator, denominator).
exact : F64 -> (Bool, Int, Int) .
exact x =
  bits = Num.bits x;
  raw = if bits < 0 then bits + 18446744073709551616 else bits;
  biased = (raw / 4503599627370496) % 2048;
  low = raw % 4503599627370496;
  mantissa = if biased == 0 then low else low + 4503599627370496;
  power = (if biased == 0 then 1 else biased) - 1075;
  (raw >= 9223372036854775808, if power >= 0 then mantissa * 2 ^ power else mantissa, if power >= 0 then 1 else 2 ^ (0 - power)).

# A fraction to the nearest whole number, a tie going to the even one.
nearest top bottom =
  whole = top / bottom;
  twice = 2 * (top - whole * bottom);
  if twice > bottom or (twice == bottom and whole % 2 == 1) then whole + 1 else whole.

digitsOf n = "{n}".

# A float with a fixed number of decimals, as Python's '{:.Nf}' writes it: the exact value
# rounded, a tie going to the even digit. A negative value that rounds to zero keeps its sign.
fixed : Int -> F64 -> String .
fixed places x = case exact x of (negative, top, bottom) ->
  (unit = 10 ^ places;
   scaled = nearest (top * unit) bottom;
   text = digitsOf (scaled % unit);
   "{if negative then "-" else ""}{scaled / unit}{if places == 0 then "" else ".{String.repeat (places - String.len text) "0"}{text}"}").
fixed9 : F64 -> String .
fixed9 x = fixed 9 x.

# The decimal exponent of a positive fraction: the k with 10^k <= value < 10^(k+1).
# `guess` is within one of it (from the bit length), so the two steps are enough.
exponent10 top bottom guess =
  above = fn k -> if k >= 0 then top >= bottom * 10 ^ k else top * 10 ^ (0 - k) >= bottom;
  if above (guess + 1) then guess + 1 else if above guess then guess else guess - 1.

# The value to `count` significant digits: (digits as a whole number, decimal exponent).
significant top bottom k count =
  shift = count - 1 - k;
  rounded = if shift >= 0 then nearest (top * 10 ^ shift) bottom else nearest top (bottom * 10 ^ (0 - shift));
  if rounded >= 10 ^ count then (rounded / 10, k + 1) else (rounded, k).

# The text of digits d1..dn with exponent k as Python's repr lays a float out: plain between
# 1e-4 and 1e16 (with .0 on a whole number), else d.ddde+XX.
laidOut digits k =
  stripped = String.join "" (L.reverse (L.dropWhile (fn c -> c == "0") (L.reverse (List.map (fn i -> String.slice digits i (i + 1)) (L.takeWhile (fn i -> i < String.len digits) (List.range 0 (String.len digits)))))));
  d = if stripped == "" then "0" else stripped;
  n = String.len d;
  if k < 0 - 4 or k >= 16 then
    "{String.slice d 0 1}{if n > 1 then "." + String.slice d 1 n else ""}e{if k < 0 then "-" else "+"}{if (if k < 0 then 0 - k else k) < 10 then "0" else ""}{if k < 0 then 0 - k else k}"
  else if k < 0 then "0.{String.repeat (0 - k - 1) "0"}{d}"
  else if n <= k + 1 then "{d}{String.repeat (k + 1 - n) "0"}.0"
  else "{String.slice d 0 (k + 1)}.{String.slice d (k + 1) n}".

# A finite float as Python's repr and json.dumps write it: the fewest digits that read back
# as the same float.
real : F64 -> String .
real x = case exact x of (negative, top, bottom) ->
  if top == 0 then (if negative then "-0.0" else "0.0")
  else (guess = (String.len (digitsOf top) - String.len (digitsOf bottom));
        k = exponent10 top bottom guess;
        found = List.fold (fn best count -> if best != "" then best else (case significant top bottom k count of (digits, k2) ->
            (text = laidOut (digitsOf digits) k2;
             case Try.parseF64 text of Ok back -> (if Num.bits back == Num.bits (if negative then 0.0 - x else x) then text else "") | Err _ -> ""))) "" (List.range 1 17);
        "{if negative then "-" else ""}{found}").

# A float as Python's '{:g}' writes it: six significant digits, trailing zeros dropped, an
# exponent below 1e-4 and from 1e6.
general : F64 -> String .
general x = case exact x of (negative, top, bottom) ->
  if top == 0 then (if negative then "-0" else "0")
  else (case significant top bottom (exponent10 top bottom (String.len (digitsOf top) - String.len (digitsOf bottom))) 6 of (digits, k) ->
    (all = digitsOf digits;
     kept = L.reverse (L.dropWhile (fn c -> c == "0") (L.reverse (List.map (fn i -> String.slice all i (i + 1)) (L.takeWhile (fn i -> i < String.len all) (List.range 0 (String.len all))))));
     d = String.join "" kept;
     n = String.len d;
     size = if k < 0 then 0 - k else k;
     "{if negative then "-" else ""}{
       if k < 0 - 4 or k >= 6 then "{String.slice d 0 1}{if n > 1 then "." + String.slice d 1 n else ""}e{if k < 0 then "-" else "+"}{if size < 10 then "0" else ""}{size}"
       else if k < 0 then "0.{String.repeat (0 - k - 1) "0"}{d}"
       else if n <= k + 1 then "{d}{String.repeat (k + 1 - n) "0"}"
       else "{String.slice d 0 (k + 1)}.{String.slice d (k + 1) n}"}")).

# A whole number with a comma between each three digits, as Python's '{:,}' writes it.
grouped : Int -> String .
grouped n =
  digits = digitsOf (if n < 0 then 0 - n else n);
  first = (String.len digits - 1) % 3 + 1;
  "{if n < 0 then "-" else ""}{String.slice digits 0 first}{String.join "" (List.map (fn i -> "," + String.slice digits (first + 3 * i) (first + 3 * i + 3)) (L.takeWhile (fn i -> first + 3 * i < String.len digits) (List.range 0 (String.len digits))))}".

# SHA-256 of a file through a tool, for a file a tool wrote in the same statement (which
# readBytes may not read there).
fileDigest path = List.fold (fn first word -> if first == "" then word else first) ""
  (String.words (must ["sh", "-c", "if command -v sha256sum > /dev/null; then sha256sum < \"$1\"; else shasum -a 256 < \"$1\"; fi", "sh", path] 0)).

# --- tools with long or binary output ---
# A file a tool wrote, on standard output; the last of it as text (for an error message).
show path = case Proc.streamNow (ProcessSpec ["cat", path] "" [] "" 0) of _ -> Unit.
tail path = case Proc.runNow (ProcessSpec ["tail", "-c", "6000", path] "" [] "" 0) of Ok (ProcessResult _ out _) -> out | Err why -> why.


# A tool with its two outputs, one after the other, in a file: its exit status, or -1 and
# why it did not finish. `limit` is in milliseconds; 0 is no limit.
into log limit argv = case Proc.runNow (ProcessSpec (List.concat [["sh", "-c", "log=\"$1\"; shift; \"$@\" > \"$log\" 2> \"$log.err\"; status=$?; cat \"$log.err\" >> \"$log\"; rm -f \"$log.err\"; exit $status", "sh", log], argv]) "" [] "" limit) of
    Ok (ProcessResult code _ _) -> (code, "")
  | Err why -> (0 - 1, case L.last (Str.split "\": " why) of Some reason -> reason | None -> why).
holds needle path = case run ["grep", "-F", "-q", "--", needle, path] 0 of (0, _, _) -> True | _ -> False.

# --- whole JSON documents ---
# Any JSON value laid out as json.dumps(indent=2) does, opening at `depth`.
pyJson : Int -> (value : J.Json | measure value) -> String .
pyJson depth value = case value of
    J.JNull -> "null"
  | J.JBool b -> (if b then "true" else "false")
  | J.JNum n -> "{n}"
  | J.JReal digits -> (if not (String.contains "." digits or String.contains "e" digits or String.contains "E" digits) then (if digits == "-0" then "0" else digits)
                       else (case Try.parseF64 digits of Ok x -> real x | Err _ -> digits))
  | J.JStr words -> text words
  | J.JArr items -> array depth (L.reverse (pyItems (depth + 1) items []))
  | J.JObj fields -> (if fields == [] then "\{}" else "\{\n{String.join ",\n" (L.reverse (pyFields (depth + 1) fields []))}\n{pad depth}}").
pyItems : Int -> (items : List J.Json | measure items) -> List String -> List String .
pyItems depth items done = case items of [] -> done | item :: rest -> pyItems depth rest (pyJson depth item :: done).
pyFields : Int -> (fields : List (String, J.Json) | measure fields) -> List String -> List String .
pyFields depth fields done = case fields of [] -> done | (name, inner) :: rest -> pyFields depth rest ("{pad depth}{text name}: {pyJson depth inner}" :: done).

# --- paths and environments ---
# A path as one absolute name without links, when its folder exists; else as given.
resolved path = case run ["sh", "-c", "cd \"$(dirname \"$1\")\" 2>/dev/null && printf '%s/%s' \"$(pwd -P)\" \"$(basename \"$1\")\"", "sh", path] 0 of
  (status, out, _) -> if status == 0 then out else path.

# A tool run with only these SDRAM_ settings in its environment, whatever the caller's
# shell has exported: (status, output, errors).
apart settings argv = run (List.concat [
  ["sh", "-c", "for v in $(env | sed -n 's/^\\(SDRAM_[A-Za-z0-9_]*\\)=.*/\\1/p'); do unset $v; done; exec env \"$@\"", "sh"],
  List.map (fn pair -> case pair of (name, value) -> "{name}={value}") settings, argv]) 0.
