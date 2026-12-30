# Intent: the parts of the pipeline RTL check (check_pipeline_rtl.sol) that touch no file
# and start no tool: the command line and its rules, the name of the usual output folder,
# the guest's multiplication constants, the image as the testbench reads it, and the line a
# passing simulation must print. test_check_pipeline_rtl.sol checks them.
P = use "perf".
C = use "checks".
L = use "std/list".
Str = use "std/string".
Ord = use "std/order".

here = "boards/tangnano20k/sdram".
usage = "usage: check_pipeline_rtl.sol [--generated DIRECTORY] [--out DIRECTORY] [--compressed] [--simulator iverilog|verilator] [--timeout SECONDS] [--cache-line-bits 7..12] [--cache-ways 1|2] [--cdc-bridge] [--boot-loader] [--uart-bit-cycles N] [--pin-model] [--pin-freq-mhz N] [--pin-phase-degrees D] [--pin-tac-ns T] [--burst-rtl FILE] [--sdram-rtl FILE] [--rom-file FILE] [--loader-command R|D|H|U] [--upload-pattern zero|ones|sequence] [--upload-words N] [--raw-readback]".
link = "\nOUTPUT_ARCH(riscv)\nENTRY(_start)\nMEMORY \{ RAM (rwx) : ORIGIN = 0x80000000, LENGTH = 8M }\nSECTIONS \{\n  .text : \{ KEEP(*(.text.entry)) *(.text .text.*) } > RAM\n  .rodata : \{ *(.rodata .rodata.*) } > RAM\n  .data : \{ *(.data .data.* .sdata .sdata.*) } > RAM\n  .bss : \{ *(.bss .bss.* .sbss .sbss.* COMMON) } > RAM\n}\n".

flags = ["--compressed", "--cdc-bridge", "--boot-loader", "--pin-model", "--raw-readback"].
valued = ["--generated", "--out", "--simulator", "--timeout", "--cache-line-bits", "--cache-ways", "--uart-bit-cycles", "--pin-freq-mhz", "--pin-phase-degrees", "--pin-tac-ns",
          "--burst-rtl", "--sdram-rtl", "--rom-file", "--loader-command", "--upload-pattern", "--upload-words"].
option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" and String.startsWith "--" word then { o | bad = "argument {o.waiting}: expected one argument" }
  else if o.waiting != "" then { o | given = (o.waiting, word) :: o.given, waiting = "" }
  else if List.any (fn name -> name == word) flags then { o | given = (word, "yes") :: o.given }
  else if List.any (fn name -> name == word) valued then { o | waiting = word }
  else if equals > 0 and List.any (fn name -> name == String.slice word 0 equals) valued then { o | given = (String.slice word 0 equals, String.slice word (equals + 1) (String.len word)) :: o.given }
  else { o | bad = "unrecognized arguments: {word}" }.
valueOf name o usual = case L.find (fn pair -> case pair of (key, _) -> key == name) o.given of Some (_, text) -> text | None -> usual.
on name o = valueOf name o "" != "".
whole name o usual = case Str.toInt (valueOf name o usual) of Ok n -> n | Err _ -> 0.
real : String -> F64 .
real text = case Try.parseF64 text of Ok x -> x | Err _ -> 0.0.
isReal text = case Try.parseF64 text of Ok _ -> True | Err _ -> False.
isWhole text = case Str.toInt text of Ok _ -> True | Err _ -> False.
oneOf choices text = List.any (fn choice -> choice == text) choices.

# The pin timing in force, and whether it is the usual one (48 MHz, 180 degrees, no delay).
# A value that is not a number fails both comparisons, so it is refused with the rest.
phaseOk : F64 -> Bool .
phaseOk degrees = degrees >= 1.0 and degrees <= 359.0.
tacOk : F64 -> Int -> Bool .
tacOk tac mhz = tac >= 0.0 and tac < 1000.0 / F64.ofInt mhz.
usualPins : Int -> F64 -> F64 -> Bool .
usualPins mhz degrees tac = mhz == 48 and degrees == 180.0 and tac == 0.0.

check o =
  bit = whole "--uart-bit-cycles" o "868";
  mhz = whole "--pin-freq-mhz" o "48";
  words = whole "--upload-words" o "512";
  command = valueOf "--loader-command" o "R";
  choice = fn name choices usual -> if oneOf choices (valueOf name o usual) then "" else "argument {name}: invalid choice: '{valueOf name o usual}' (choose from {String.join ", " choices})";
  choices = List.filter (fn why -> why != "") [choice "--simulator" ["iverilog", "verilator"] "iverilog", choice "--cache-line-bits" ["7", "8", "9", "10", "11", "12"] "11",
    choice "--cache-ways" ["1", "2"] "2", choice "--loader-command" ["R", "D", "H", "U"] "R", choice "--upload-pattern" ["zero", "ones", "sequence"] "zero"];
  if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
  else (case L.find (fn name -> not (isWhole (valueOf name o "1"))) ["--timeout", "--uart-bit-cycles", "--pin-freq-mhz", "--upload-words"] of
      Some name -> "argument {name}: invalid int value: '{valueOf name o ""}'"
    | None -> (case L.find (fn name -> not (isReal (valueOf name o "1")) and valueOf name o "1" != "nan") ["--pin-phase-degrees", "--pin-tac-ns"] of
        Some name -> "argument {name}: invalid float value: '{valueOf name o ""}'"
      | None -> (case choices of
          why :: _ -> why
        | [] ->
            if bit < 32 or bit > 1024 or bit % 2 != 0 then "--uart-bit-cycles must be even and between 32 and 1024"
            else if on "--pin-model" o and not (on "--boot-loader" o) then "--pin-model currently requires --boot-loader"
            else if mhz < 1 or mhz > 100 then "--pin-freq-mhz must be between 1 and 100"
            else if not (phaseOk (real (valueOf "--pin-phase-degrees" o "180"))) then "--pin-phase-degrees must be between 1 and 359"
            else if not (tacOk (real (valueOf "--pin-tac-ns" o "0")) mhz) or not (isReal (valueOf "--pin-tac-ns" o "0")) then "--pin-tac-ns must be finite, nonnegative and less than one clock"
            else if not (on "--pin-model" o) and not (usualPins mhz (real (valueOf "--pin-phase-degrees" o "180")) (real (valueOf "--pin-tac-ns" o "0"))) then "pin timing overrides require --pin-model"
            else if command != "R" and not (on "--boot-loader" o) then "--loader-command requires --boot-loader"
            else if on "--upload-pattern" o and not (on "--boot-loader" o and command == "U") then "--upload-pattern requires --boot-loader --loader-command U"
            else if words < 1 or words > 16384 then "--upload-words must be 1..16384"
            else if on "--raw-readback" o and not (on "--upload-pattern" o and on "--rom-file" o) then "--raw-readback requires --upload-pattern and --rom-file"
            else if on "--timeout" o and whole "--timeout" o "1" < 1 then "--timeout must be a positive number of seconds"
            else ""))).

ascending : List String -> List String .
ascending names = L.sortWith (fn a b -> if a < b then Ord.Less else if a == b then Ord.Equal else Ord.Greater) names.
baseName path = case L.last (Str.split "/" path) of Some name -> name | None -> path.
stem path = case L.reverse (Str.split "." (baseName path)) of _ :: (first :: more) -> String.join "." (L.reverse (first :: more)) | _ -> baseName path.
sha path = Hex.encode (Sha256.bytes (unwrap (readBytes path))).
hex8 n = "{C.hex4 (n / 65536)}{C.hex4 (n % 65536)}".
# A number in hex without leading zeros, as Python's hex() writes it after "0x".
plainHex n = (digits = hex8 n; kept = L.dropWhile (fn c -> c == "0") (List.map (fn i -> String.slice digits i (i + 1)) (P.upTo 8)); if kept == [] then "0" else String.join "" kept).
hexValue text = List.fold (fn sum code -> sum * 16 + (if code >= 97 then code - 87 else if code >= 65 then code - 55 else code - 48)) 0 (Str.codes text).
isHex text = P.allOf (fn c -> (c >= 48 and c <= 57) or (c >= 97 and c <= 102) or (c >= 65 and c <= 70)) text.
# A path as it was given, without a doubled or final "/" or a leading "./".
tidy path =
  parts = List.filter (fn part -> part != "" and part != ".") (Str.split "/" path);
  "{if String.startsWith "/" path then "/" else ""}{String.join "/" parts}".


# --- what the check derives from the command line ---
# The pin timing as the testbench parameters and the receipt carry it: a usual phase is the
# whole number 180, a given one a float; the delay is always a float.
phaseText o = if on "--pin-phase-degrees" o then C.real (real (valueOf "--pin-phase-degrees" o "180")) else "180".
tacText o = C.real (real (valueOf "--pin-tac-ns" o "0")).

# The usual output folder: every option that changes what is simulated is in its name, so
# two different experiments never share a folder. `adapter` and `controller` are the stems
# of replacement burst and SDRAM RTL files, or "" for the repository's own.
folderName o adapter controller =
  bit = whole "--uart-bit-cycles" o "868";
  mhz = whole "--pin-freq-mhz" o "48";
  command = valueOf "--loader-command" o "R";
  pattern = valueOf "--upload-pattern" o "";
  pins = on "--pin-model" o;
  String.join "" ["output/tangnano20k/pipeline-rtl", if on "--compressed" o then "-c" else "", if on "--boot-loader" o then "-loader" else "", if on "--cdc-bridge" o then "-cdc" else "",
    if pins then "-pins" else "", if bit != 868 then "-uart{bit}" else "",
    if command == "D" then "-dump" else if command == "H" then "-extended" else if command == "U" then "-framed" else "",
    if pattern != "" then "-upload-{pattern}-{whole "--upload-words" o "512"}" else "", if on "--raw-readback" o then "-raw" else "",
    if pins and not (usualPins mhz (real (valueOf "--pin-phase-degrees" o "180")) (real (valueOf "--pin-tac-ns" o "0"))) then "-f{mhz}-p{phaseText o}-t{C.general (real (valueOf "--pin-tac-ns" o "0"))}" else "",
    if adapter != "" then "-adapter-{adapter}" else "", if controller != "" then "-controller-{controller}" else "",
    "-w{valueOf "--cache-ways" o "2"}-l{valueOf "--cache-line-bits" o "11"}-{valueOf "--simulator" o "iverilog"}"].

# The guest with -123456789 * 12345 written in as its MUL, MULH and MULHU must give it:
# the low word, the signed high word and the high word of the unsigned product.
product = 0 - 123456789 * 12345.
mulLow = "0x{plainHex (product % 4294967296)}".
mulHigh = "{Num.floor (F64.ofInt product / 4294967296.0)}".
mulUnsignedHigh = "{(4294967296 - 123456789) * 12345 / 4294967296}".
withProducts guest = String.replace "MUL_LOW" mulLow (String.replace "MUL_HIGH" mulHigh (String.replace "MUL_UNSIGNED_HIGH" mulUnsignedHigh guest)).

# The bytes of an upload pattern, and a guest padded with zeros to whole words.
patternBytes pattern words = List.map (fn i -> if pattern == "zero" then 0 else if pattern == "ones" then 255 else (i * 73 + 19) % 256) (P.upTo (words * 4)).
padded bytes = List.concat [bytes, List.map (fn _ -> 0) (P.upTo ((4 - List.len bytes % 4) % 4))].
# The image as $readmemh takes it: one little-endian word a line.
imageHex bytes = case List.fold (fn state byte -> case state of (held, done) -> (case held of
    [c, b, a] -> ([], hex8 (a + 256 * b + 65536 * c + 16777216 * byte) :: done)
  | _ -> (byte :: held, done))) ([], []) bytes of (_, done) -> String.join "\n" (L.reverse done) + "\n".

# The line a passing simulation prints, by what was asked of the loader.
expectedLine boot command pattern =
  if pattern != "" then "PASS: ROM I/U/C upload-only" else if command == "D" then "PASS: debug ROM memory dump" else if command == "H" then "PASS: extended ROM T/Q/V/H UART loader"
  else if command == "U" then "PASS: ROM I/U/C/G framed upload" else if boot then "PASS: actual ROM UART loader" else "PASS: pipeline/cache guest".

# A command line taken in, one word at a time.
parsed words = List.fold option { given = [], waiting = "", bad = "" } words.

# For the reset check (check_pipeline_reset.sol): one core under its own module name, so
# that a baseline and a candidate fit in one simulation: Ok the text, or why the
# file is not a generated core.
renamedCore name text =
  safe = P.svSafe text;
  if Str.count "module sdram_pipeline_risc\n" safe == 1 then Ok (String.replace "module sdram_pipeline_risc\n" "module {name}_core\n" safe)
  else Err "{name}: expected exactly one \"module sdram_pipeline_risc\", found {Str.count "module sdram_pipeline_risc\n" safe}".
