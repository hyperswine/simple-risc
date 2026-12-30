# Intent: load a flat binary into SimpleRisc over its UART, run it, and print its output.
# Run from the repository root:
#
#   sol boards/tangnano20k/run_program.sol IMAGE.bin [--input TEXT] [--port PORT] [--freq-mhz 96]
#   sol boards/tangnano20k/run_program.sol IMAGE.bin [--input TEXT] --frame OUT.hex
#       (no board: write the host byte stream for tb_program.v instead)
#   sol boards/tangnano20k/run_program.sol --identify [--port PORT] [--freq-mhz 96] [--manifest FILE]
#
# The host protocol is the boot ROM's: 'P', the word count (16-bit little endian), the words
# (little endian), then 'R'. The ROM loads the image at 0x80000000 and runs it there. INPUT
# is sent after 'R'. Output is printed until the program ends and the ROM sends "DONE".
#
# --protocol u uses the checked upload instead: 'I' for the board's identity, 'U' with
# CRC-32s, 'C' to read the stored CRC back, 'G' to start (rom_protocol.sol). --identify and
# --manifest ask for the identity first with either protocol and refuse a board that is not
# the expected one.
#
# --ram-base 0x80000000 sends 'H' instead of 'R'. Only the separate RV64 core (rv64/), which
# still has a hardware loader, uses it; the RV32 images always run through the ROM's 'R'.
#
# The port is opened once and kept open: closing and reopening the BL616 bridge's UART while
# the FPGA is sending wedges it until the board is replugged (see README.md). On the way
# out, Ctrl-C (0x03) stops a program that is still running before the port is closed.
#
# Exit status: 0 when the program ended with DONE (or the frame or identity was written),
# 1 when it did not or the board refused, 2 for a wrong command line.
#
# The recursion here (the escapes of --input, the wait for DONE) has no proved bound: the
# wait ends on the clock, so the file is marked unsafe as a whole.
unsafe program.
R = use "rom_protocol".
L = use "std/list".

usage = "usage: run_program.sol [IMAGE] [--input TEXT] [--port PORT] [--freq-mhz MHZ] [--ram-base 0|0x80000000] [--timeout SECONDS] [--frame OUT.hex] [--identify] [--protocol p|u] [--manifest FILE]".

defaults = { image = "", input = "", port = "/dev/cu.usbserial-20250303171", freq = "96", ramBase = "0", timeout = "10",
             frame = "", identify = False, protocol = "p", manifest = "", waiting = "", bad = "" }.

valued = ["--input", "--port", "--freq-mhz", "--ram-base", "--timeout", "--frame", "--protocol", "--manifest"].

given name value o =
  if name == "--input" then { o | input = value } else if name == "--port" then { o | port = value }
  else if name == "--freq-mhz" then { o | freq = value } else if name == "--ram-base" then { o | ramBase = value }
  else if name == "--timeout" then { o | timeout = value } else if name == "--frame" then { o | frame = value }
  else if name == "--protocol" then { o | protocol = value } else { o | manifest = value }.

option o word =
  equals = String.indexOf "=" word;
  if o.bad != "" then o
  else if o.waiting != "" then given o.waiting word { o | waiting = "" }
  else if word == "--identify" then { o | identify = True }
  else if List.any (fn name -> name == word) valued then { o | waiting = word }
  else if String.startsWith "--" word and equals > 0 and List.any (fn name -> name == String.slice word 0 equals) valued
    then given (String.slice word 0 equals) (String.slice word (equals + 1) (String.len word)) o
  else if String.startsWith "-" word then { o | bad = "unrecognized arguments: {word}" }
  else if o.image == "" then { o | image = word }
  else { o | bad = "unrecognized arguments: {word}" }.

# What --input stands for as bytes: \n, \r, \t, \\, \', \", \a, \b, \f, \v, \xHH and up to
# three octal digits are escapes; every other byte is itself.
octal code = code >= 48 and code <= 55.
hexOf code = if code >= 48 and code <= 57 then code - 48 else if code >= 97 and code <= 102 then code - 87 else if code >= 65 and code <= 70 then code - 55 else 0 - 1.
unescaped codes = case codes of
    [] -> []
  | 92 :: 120 :: a :: b :: rest -> if hexOf a >= 0 and hexOf b >= 0 then (hexOf a * 16 + hexOf b) :: unescaped rest else 92 :: 120 :: unescaped (a :: b :: rest)
  | 92 :: c :: rest ->
      if c == 110 then 10 :: unescaped rest else if c == 114 then 13 :: unescaped rest else if c == 116 then 9 :: unescaped rest
      else if c == 92 or c == 39 or c == 34 then c :: unescaped rest
      else if c == 97 then 7 :: unescaped rest else if c == 98 then 8 :: unescaped rest
      else if c == 102 then 12 :: unescaped rest else if c == 118 then 11 :: unescaped rest
      else if octal c then (digits = c :: L.takeWhile octal (List.take 2 rest);
                            (List.fold (fn total d -> total * 8 + d - 48) 0 digits) % 256 :: unescaped (List.drop (List.len digits - 1) rest))
      else 92 :: unescaped (c :: rest)
  | c :: rest -> c :: unescaped rest.
inputBytes text = unwrap (Bytes.fromList (unescaped (Bytes.toList (R.ascii text)))).

# 'P', the word count, the padded image, 'R' (or 'H' for the RV64 core) and the input.
frameBytes image text high =
  padded = R.padImage image;
  count = Bytes.len padded / 4;
  if count > 16384 then Err "image is {count} words; SimpleRisc's memory holds 16384"
  else Ok (Bytes.concat [R.ascii "P", Bytes.putU16le count, padded, R.ascii (if high then "H" else "R"), text]).

# A byte stream as hex, one byte to a line, for tb_program.v.
hexLines bytes = (hex = Hex.encode bytes;
  String.join "" (List.map (fn i -> "{String.slice hex (2 * i) (2 * i + 2)}\n") (L.takeWhile (fn i -> i < Bytes.len bytes) (List.range 0 (Bytes.len bytes))))).

# Bytes from the board as the terminal shows them: each byte as the character of that number.
# A byte of 128 or more is written as that character's two UTF-8 bytes.
shown bytes = Str.fromCodes (L.concatMap (fn code -> if code < 128 then [code] else [192 + code / 64, 128 + code % 64]) (Bytes.toList bytes)).
Str = use "std/string".
lastFour bytes = case Bytes.slice (if Bytes.len bytes > 4 then Bytes.len bytes - 4 else 0) (if Bytes.len bytes > 4 then 4 else Bytes.len bytes) bytes of Ok tail -> tail | Err _ -> bytes.

# Print what the program sends until its output ends with DONE or the time is up.
# Answers whether DONE came.
listen deadline tail port =
  if R.same tail (R.ascii "DONE") then (Ok True, port)
  else if Sys.uptimeMs Unit >= deadline then (Ok False, port)
  else case Serial.read 4096 50 port of
      (Err why, port2) -> (Err (R.Link why), port2)
    | (Ok chunk, port2) -> (_ = IO.stdoutText (shown chunk); listen deadline (lastFour (Bytes.concat [tail, chunk])) port2).

# The board's identity when it is asked for, checked against what this run expects.
identified o mhz imageSize expected port =
  R.after (R.queryIdentity R.portOps (Some mhz) R.candidateClocksMhz 150 120 port) (fn identity port1 ->
    (case R.checkCompatibility identity { R.anything | cpuMhz = Some (Num.round mhz), imageBytes = imageSize,
                                         requiredCaps = if o.protocol == "u" then "UICG" else "PH", manifest = expected } of
        Ok _ -> (Ok identity, port1)
      | Err fault -> (Err fault, port1))).

# A write, then True: there is a program to listen to.
sent bytes port = case Serial.write bytes port of (Ok _, port1) -> (Ok True, port1) | (Err why, port1) -> (Err (R.Link why), port1).

# Everything done with the open port. Answers the exit status.
session o mhz timeoutMs image hasImage text frame expected port0 =
  asks = o.identify or o.manifest != "" or o.protocol == "u";
  started = if not asks then sent frame port0
    else R.after (identified o mhz (if hasImage then Some (Bytes.len image) else None) expected port0) (fn identity port1 ->
      if o.identify and not hasImage then (_ = print identity.raw; (Ok False, port1))
      else if o.protocol == "u" then
        R.after (R.uploadImage R.portOps image (identity.maxBytes / 4) True 1 (R.max 5000 timeoutMs) 120 port1) (fn _ port2 ->
          R.after (R.startGuarded R.portOps 20 port2) (fn initial port3 ->
            R.after (if Bytes.len text > 0 then R.onLink (Serial.write text port3) else (Ok Unit, port3)) (fn _ port4 ->
              (_ = IO.stdoutText (shown initial); (Ok True, port4)))))
      else sent frame port1);
  case started of
      (Err fault, port5) -> (_ = IO.stderrText "run_program: {R.kind fault}: {R.what fault}\n"; (1, port5))
    | (Ok False, port5) -> (0, port5)
    | (Ok True, port5) -> (case listen (Sys.uptimeMs Unit + timeoutMs) R.noBytes port5 of
          (Err fault, port6) -> (_ = IO.stderrText "run_program: {R.kind fault}: {R.what fault}\n"; (1, port6))
        | (Ok True, port6) -> (_ = print ""; (0, port6))
        | (Ok False, port6) ->
            (_ = IO.stderrText "\n[no DONE within {o.timeout} s; sending Ctrl-C]\n";
             (_, port7) = Serial.write (Bytes.putU8 3) port6;
             _ = Sys.sleepUs 200000;
             (1, port7))).

# End the run with a message and a status. Script.exit ends it there; the last line only
# gives these the type of whatever value the caller was after.
refuse why = _ = IO.stderrText "{usage}\nrun_program.sol: error: {why}\n"; _ = Script.exit 2; error why.
stop why = _ = IO.stderrText "{why}\n"; _ = Script.exit 1; error why.
number what text = case Try.parseF64 text of Ok x -> x | Err _ -> refuse "argument {what}: invalid float value: '{text}'".

>! o = List.fold option defaults (args Unit);
   _ = if o.bad != "" then refuse o.bad else if o.waiting != "" then refuse "argument {o.waiting}: expected one argument" else Unit;
   _ = if o.protocol != "p" and o.protocol != "u" then refuse "argument --protocol: invalid choice: '{o.protocol}' (choose from 'p', 'u')" else Unit;
   high = if o.ramBase == "0" or o.ramBase == "0x0" then False
          else if o.ramBase == "0x80000000" or o.ramBase == "2147483648" then True
          else refuse "argument --ram-base: invalid choice: '{o.ramBase}' (choose from 0, 0x80000000)";
   mhz = number "--freq-mhz" o.freq;
   timeoutMs = Num.round (number "--timeout" o.timeout * 1000.0);
   hasImage = o.image != "";
   _ = if not o.identify and not hasImage then refuse "image is required unless --identify is given" else Unit;
   image = if hasImage then (case readBytes o.image of Ok bytes -> bytes | Err why -> stop "{o.image}: {why}") else R.noBytes;
   text = inputBytes o.input;
   frame = if hasImage and (o.frame != "" or o.protocol == "p") then (case frameBytes image text high of Ok bytes -> bytes | Err why -> stop why) else R.noBytes;
   _ = if o.frame != "" then (_ = writeNow o.frame (hexLines frame); _ = print "{Bytes.len frame} bytes -> {o.frame}"; Script.exit 0) else Unit;
   name = case R.discoverPort o.port (R.candidatePorts Unit) of Ok found -> found | Err fault -> stop "run_program: {R.kind fault}: {R.what fault}";
   expected = if o.manifest == "" then None else (case R.manifestExpectations o.manifest of Ok e -> Some e | Err fault -> stop "run_program: {R.kind fault}: {R.what fault}");
   port = case Serial.open name (R.baudForMhz mhz) of Ok opened -> opened | Err why -> stop why;
   # The Arty S7's FTDI bridge drops what is written in roughly the first second after the
   # port opens (measured: 0.3 s too short, 1 s enough); SIMPLE_RISC_PORT_SETTLE=1 waits
   # that out and discards what came in meanwhile. The Tang Nano needs none.
   settleMs = case Sys.env "SIMPLE_RISC_PORT_SETTLE" of Ok value -> (case Try.parseF64 value of Ok x -> Num.round (x * 1000.0) | Err _ -> 0) | Err _ -> 0;
   (_, settled) = if settleMs > 0 then (_ = Sys.sleepUs (settleMs * 1000); (ops = R.portOps; ops.drain 5 200 port)) else (Ok R.noBytes, port);
   (status, used) = session o mhz timeoutMs image hasImage text frame expected settled;
   _ = Serial.close used;
   Script.exit status.
