# Intent: separate verified upload, computation, sustained output and paced readback on a
# board. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/diagnose_output.sol --out NEW_DIRECTORY --build-only
#   sol boards/tangnano20k/sdram/diagnose_output.sol --out NEW_DIRECTORY --bitstream FILE
#       [--port DEVICE] [--freq-mhz 48] [--repeat 3] [--timeout 30]
#       [--uploads-only [--raw-readback] [--pattern-order zero,ones,sequence]]
#
#   --out             new output directory; never overwrites evidence
#   --bitstream       path to the image already programmed into SRAM (its hash is recorded)
#   --uploads-only    do not execute guests; compare receive CRC to three memory readback CRCs
#   --raw-readback    also require diagnostic D capability and compare every raw word plus XOR
#   --pattern-order   permutation of zero,ones,sequence; separates cold fills from data-pattern order
#
# Uses one open UART throughout. Does not program the FPGA: pass the path of the bitstream
# that is loaded, and the matching clock. The signature reporter is a second guest; it
# reads memory left by the first. It still relies on the UART, so a missing reporter
# response is inconclusive.
#
# NEW_DIRECTORY gets a copy of the sources used, the four guests, results.json (written as
# not passed first), and for each guest run NAME.uart.bin and NAME.signature.bin.
# Exit status: 0 when everything matched; 1 for a difference or a failure, with the reason
# on standard error; 2 for a wrong command line.
unsafe program.
D = use "diagnostic".
R = use "../rom_protocol".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".

here = "boards/tangnano20k/sdram".
usage = "usage: diagnose_output.sol --out NEW_DIRECTORY [--build-only] [--uploads-only] [--raw-readback] [--pattern-order ORDER] [--port DEVICE] [--freq-mhz MHZ] [--bitstream FILE] [--repeat N] [--timeout SECONDS]".

flags = ["--build-only", "--uploads-only", "--raw-readback"].
valued = ["--out", "--pattern-order", "--port", "--freq-mhz", "--bitstream", "--repeat", "--timeout"].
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

real : String -> F64 .
real text = case Try.parseF64 text of Ok x -> x | Err _ -> 0.0.
positive : F64 -> Bool .
positive x = x > 0.0.

check o =
  order = Str.split "," (valueOf "--pattern-order" o "zero,ones,sequence");
  if o.bad != "" then o.bad else if o.waiting != "" then "argument {o.waiting}: expected one argument"
  else if not (on "--out" o) then "the following arguments are required: --out"
  else (case L.find (fn name -> (case Try.parseF64 (valueOf name o "1") of Ok _ -> False | Err _ -> True)) ["--freq-mhz", "--timeout"] of
      Some name -> "argument {name}: invalid float value: '{valueOf name o ""}'"
    | None -> (case Str.toInt (valueOf "--repeat" o "3") of
        Err _ -> "argument --repeat: invalid int value: '{valueOf "--repeat" o ""}'"
      | Ok repeat ->
          if repeat < 1 or not (positive (real (valueOf "--timeout" o "30"))) then "repeat and timeout must be positive"
          else if on "--raw-readback" o and not (on "--uploads-only" o) then "--raw-readback requires --uploads-only"
          else if List.len order != 3 or not (List.all (fn pattern -> List.any (fn given -> given == pattern) order) D.patterns) then "--pattern-order must be a permutation of zero,ones,sequence"
          else if not (positive (real (valueOf "--freq-mhz" o "48"))) then "--freq-mhz must be positive"
          else if not (on "--build-only" o) and not (on "--bitstream" o) then "physical diagnostics require --bitstream for image provenance"
          else "")).

fail status why = _ = IO.stderrText "{why}\n"; status.
stop status = { status = status, out = "", report = J.JNull, o = { image = "", given = [], waiting = "", bad = "" } }.
sha path = Hex.encode (Sha256.bytes (unwrap (readBytes path))).
save out report = writeNow "{out}/results.json" (C.pyJson 0 report + "\n").

guests = [("silent", "-DOUTPUT_MODE=0"), ("burst", "-DOUTPUT_MODE=1"), ("paced", "-DOUTPUT_MODE=2"), ("reporter", "-DREPORT_SIGNATURE")].
sources = ["{here}/diagnose_output.sol", "{here}/diagnostic.sol", "{here}/checks.sol", "{here}/output_diagnostic.c", "{here}/link.ld", "boards/tangnano20k/c/crt0.S", "boards/tangnano20k/rom_protocol.sol"].

# Bytes into a file at once (writeNow takes text only): as hex through a tool.
keepBytes path bytes = case Proc.runNow (ProcessSpec ["perl", "-e", "open(F, '>', $ARGV[0]) or die $!; binmode F; print F pack('H*', join('', <STDIN>));", path] "" [] (Hex.encode bytes) 0) of
    Ok (ProcessResult 0 _ _) -> Unit
  | Ok (ProcessResult _ _ err) -> error "{path}: {err}"
  | Err why -> error "{path}: {why}".

# Everything before the board: the new folder, the copied sources, the guests, the first report.
prepare o =
  out = valueOf "--out" o "";
  mhz = real (valueOf "--freq-mhz" o "48");
  bitstream = valueOf "--bitstream" o "";
  uploadsOnly = on "--uploads-only" o;
  case C.run ["mkdir", out] 0 of
      (0, _, _) -> (
        _ = List.map (fn source -> C.must ["cp", source, out] 0) sources;
        built = if uploadsOnly then [] else List.map (fn guest -> case guest of (name, define) -> (
          _ = C.must ["riscv64-unknown-elf-gcc", "-march=rv32im_zicsr", "-mabi=ilp32", "-mcmodel=medany", "-O2", "-Wall", "-Wextra", "-ffreestanding", "-fno-builtin",
                      "-nostdlib", "-nostartfiles", "-Wl,--no-warn-rwx-segments", define, "-T", "{here}/link.ld", "boards/tangnano20k/c/crt0.S", "{here}/output_diagnostic.c", "-o", "{out}/{name}.elf"] 0;
          _ = C.must ["riscv64-unknown-elf-objcopy", "-O", "binary", "{out}/{name}.elf", "{out}/{name}.bin"] 0;
          (name, J.JStr (C.fileDigest "{out}/{name}.bin")))) guests;
        digest = D.reference Unit;
        report = J.JObj [("passed", J.JBool False),
          # The usual clock is recorded as the whole number it is, a given one as a float (as before).
          ("cpu_mhz", J.JReal (if on "--freq-mhz" o then C.real mhz else "48")), ("baud", J.JNum (R.baudForMhz mhz)), ("cases", J.JArr []),
          ("bitstream_sha256", if bitstream == "" then J.JNull else J.JStr (sha bitstream)), ("images", J.JObj built),
          ("source_sha256", J.JStr (sha "{here}/output_diagnostic.c")), ("linker_sha256", J.JStr (sha "{here}/link.ld")), ("runner_sha256", J.JStr (sha "{here}/diagnose_output.sol")),
          ("pattern_order", J.JArr (List.map J.JStr (Str.split "," (valueOf "--pattern-order" o "zero,ones,sequence")))), ("reference_digest", J.JNum digest)];
        _ = save out report;
        if on "--build-only" o then (
          _ = save out (J.set "build_only" (J.JBool True) report);
          _ = print "Built four diagnostic guests; reference digest {R.hex8 digest}";
          stop 0)
        else { status = 0 - 1, out = out, report = report, o = o })
    | (_, _, why) -> stop (fail 1 "{out}: the output directory must be new ({String.trim why})").

# Everything done with the open port: (report, Some fault, link).
session o out report images port0 =
  mhz = real (valueOf "--freq-mhz" o "48");
  timeoutMs = Num.round (real (valueOf "--timeout" o "30") * 1000.0);
  raw = on "--raw-readback" o;
  case R.after (R.queryIdentity R.portOps (Some mhz) R.candidateClocksMhz 150 120 port0) (fn identity port1 ->
      (case R.checkCompatibility identity { R.anything | cpuMhz = Some (Num.round mhz), requiredCaps = if raw then "UICGD" else "UICG" } of
          Ok _ -> (Ok identity, port1)
        | Err fault -> (Err fault, port1))) of
      (Err fault, port2) -> (report, Some fault, port2)
    | (Ok identity, port2) -> (
        known = J.set "identity" (J.JStr identity.raw) report;
        if on "--uploads-only" o then (case D.probeUploads R.portOps timeoutMs raw (Str.split "," (valueOf "--pattern-order" o "zero,ones,sequence")) port2 of
          (cases, port3) -> (J.set "phase" (J.JStr "upload probes complete; no guest executed")
            (J.set "passed" (J.JBool (List.all (fn entry -> D.flagOf "passed" entry) cases)) (J.set "upload_probes" (J.JArr cases) known)), None, port3))
        else D.runGuests R.portOps images (case J.get "reference_digest" report of Ok value -> (case J.num value of Ok n -> n | Err _ -> 0) | Err _ -> 0)
               timeoutMs (unwrap (Str.toInt (valueOf "--repeat" o "3")))
               { bytes = fn name bytes -> keepBytes "{out}/{name}" bytes, report = fn latest -> save out latest } known port2).

plan =
  >! o = List.fold option { image = "", given = [], waiting = "", bad = "" } (args Unit);
     if check o != "" then stop (fail 2 "{usage}\ndiagnose_output.sol: error: {check o}") else prepare o.

# The guests are read here, in a statement after the one whose tools wrote them.
>! _ = if plan.status >= 0 then Script.exit plan.status else Unit;
   o = plan.o;
   images = if on "--uploads-only" o then [] else List.map (fn guest -> case guest of (name, _) -> (name, unwrap (readBytes "{plan.out}/{name}.bin"))) guests;
   port = case Serial.open (valueOf "--port" o "/dev/cu.usbserial-20250303171") (R.baudForMhz (real (valueOf "--freq-mhz" o "48"))) of
       Ok opened -> opened
     | Err why -> (_ = save plan.out (J.set "error" (J.JObj [("type", J.JStr "LinkError"), ("message", J.JStr why)]) plan.report); _ = Script.exit (fail 1 why); error why);
   (report, fault, used) = session o plan.out plan.report images port;
   # Stop any timed-out guest and let serial traffic settle before the port is closed.
   (_, stopped) = Serial.write (Bytes.putU8 3) used;
   ops = R.portOps;
   (_, quiet) = ops.drain 50 500 stopped;
   _ = Serial.close quiet;
   final = case fault of Some failure -> J.set "error" (J.JObj [("type", J.JStr (R.kind failure)), ("message", J.JStr (R.what failure))]) report | None -> report;
   _ = save plan.out final;
   Script.exit (case fault of
       Some failure -> fail 1 "{R.kind failure}: {R.what failure}"
     | None -> if D.flagOf "passed" final then 0
               else fail 1 (if on "--uploads-only" o then "Upload/readback CRC differences recorded; no guest executed." else "Diagnostic differences recorded; do not qualify this image.")).
