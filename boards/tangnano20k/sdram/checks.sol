# Intent: what the RTL and ROM check scripts share (check_*.sol here and in ../bootrom):
# running a tool and reading its exit status, the single edits they make to simulation
# copies of the RTL, SHA-256 of a text, and results files written as Python's
# json.dumps(indent=2) wrote them, so a results.json reads the same as before the port.
#
# The scripts run from the repository root and name files from there.
L = use "std/list".
Str = use "std/string".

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
