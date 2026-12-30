# Intent: tests of rom_protocol.sol ('I'/'U'/'C'/'G') against a scripted ROM, and of the write
# path a 64 KiB image takes. Run from the repository root:
#
#   sol boards/tangnano20k/test_upload.sol
#
# What each group catches:
#   whole image     a write that stops at the first partial write: the far end must receive
#                   all 65536 bytes, unchanged, through a pipe that fills up on the way
#   crc and frame   a CRC that no longer matches the ROM's bit-by-bit one; a 'U' frame with
#                   the wrong layout; an empty or oversized image let through
#   identity        an identity line read wrongly, or a malformed one accepted
#   compatibility   a board accepted although its ISA, clock, memory, loader, build or
#                   capabilities differ from what the program or the manifest expects
#   discovery       probing a port that was not named when there are several
#   query           an interrupted upload not recovered; an old ROM or a clock mismatch
#                   reported as silence; the baud rate left changed
#   upload          no retry after a timeout or a bad readback (a readback that is not
#                   compared at all sends the image once); a persistent error or
#                   ERR NOIMG reported as success
#   stackless ROM   a committed boot ROM that loads from the stack pointer
unsafe program.
R = use "rom_protocol".
J = use "std/jsondoc".
L = use "std/list".
Test = use "std/test".

# --- a scripted ROM: answers at one clock only, as the real one does ---
identity48 = "SRID1 isa=rv32imc cpu=00000030 mem=00000030 ram=00800000 max=00200000 cap=PMXQVHTUICG id=0123456789abcdef\n".

rom mhz = { boardMhz = mhz, baud = R.baudForMhz (F64.ofInt mhz), legacy = False, unresponsive = False, identityLine = R.ascii identity48,
            rx = R.noBytes, tx = [], bauds = [], uploadReplies = [], readbackReplies = [], guarded = R.noBytes,
            interrupted = False, lastCrc = 0 }.

hears f = not f.unresponsive and f.baud == R.baudForMhz (F64.ofInt f.boardMhz).
queue bytes f = { f | rx = Bytes.concat [f.rx, bytes] }.
crcOfFrame frame = case Bytes.u32le (Bytes.len frame - 4) frame of Some crc -> crc | None -> 0.

heard bytes f =
  if R.same bytes (Bytes.putU8 3) then f
  else if R.same bytes (R.ascii "I") then (
    if f.interrupted then queue (R.ascii "ERR TMO\n") { f | interrupted = False }
    else if f.legacy then f else queue f.identityLine f)
  else if R.same bytes (R.ascii "T") then queue (R.ascii "DONE") f
  else if R.startsWithBytes (R.ascii "U") bytes then (
    crc = crcOfFrame bytes;
    case f.uploadReplies of
        reply :: rest -> queue reply { f | lastCrc = crc, uploadReplies = rest }
      | [] -> queue (R.ascii "OK {R.hex8 crc}\n") { f | lastCrc = crc })
  else if R.same bytes (R.ascii "C") then (case f.readbackReplies of
        reply :: rest -> queue reply { f | readbackReplies = rest }
      | [] -> queue (R.ascii "{R.hex8 f.lastCrc}\n") f)
  else if R.same bytes (R.ascii "G") then queue f.guarded f
  else f.

romOps = {
  write = fn bytes f -> (sent = { f | tx = bytes :: f.tx }; (Ok Unit, if hears sent then heard bytes sent else sent)),
  readUntil = fn done ms f -> (Ok f.rx, { f | rx = R.noBytes }),
  drain = fn quietMs maxMs f -> (woken = if f.interrupted and hears f then queue (R.ascii "ERR TMO\n") { f | interrupted = False } else f;
                                 (Ok woken.rx, { woken | rx = R.noBytes })),
  canSetBaud = True,
  setBaud = fn baud f -> (Ok Unit, { f | baud = baud, bauds = baud :: f.bauds, rx = R.noBytes }) }.

query f = R.queryIdentity romOps (Some 48.0) R.candidateClocksMhz 150 120 f.
upload image f = R.uploadImage romOps image R.maxWordsSdram True 1 5000 120 f.

# --- helpers ---
fails kind fragment result = case result of
    Err fault -> R.kind fault == kind and String.contains fragment (R.what fault)
  | Ok _ -> False.
passes result = case result of Ok _ -> True | Err _ -> False.
bytesOf hex = unwrap (Hex.decode hex).
replace old new text = String.replace old new text.
ident = case R.parseIdentity identity48 of Ok identity -> identity | Err fault -> error (R.what fault).
check want = R.checkCompatibility ident want.

manifest = unwrap (J.parse "\{\"ready\": true, \"configuration\": \{\"compressed\": true, \"cpu_mhz\": 48, \"memory_mhz\": 48, \"ram_bytes\": 8388608}, \"rom_identity\": \{\"isa\": \"rv32imc\", \"cpu_mhz\": 48.0, \"mem_mhz\": 48, \"ram_bytes\": 8388608, \"max_bytes\": 2097152, \"build_id\": \"0123456789abcdef\"}}").
expected doc = case R.expectations doc of Ok e -> Some e | Err fault -> error (R.what fault).

# A word of a committed ROM that loads from sp (opcode 0x03 with rs1 = x2), as "name word N (hex)".
stackLoads name =
  words = List.take 508 (String.lines (readPath "boards/tangnano20k/bootrom/{name}"));
  List.filter (fn t -> t != "") (List.map (fn pair -> case pair of (index, text) ->
    (insn = R.hexValue (String.trim text);
     if band insn 127 == 3 and band (BITSHIFTR insn 15) 31 == 2 then "{name} word {index} ({text})" else "")) (L.indexed words)).

# 64 KiB through a pipe to a reader that takes it in its own time, so the write meets a full
# pipe on the way: the SHA-256 the far end computes must be the payload's.
wholeImage _ =
  payload = bytesOf (String.repeat 256 (String.join "" (List.map (fn n -> "{R.hexDigit (n / 16)}{R.hexDigit (n % 16)}") (List.range 0 255))));
  child = unwrap (Child.open ["sh", "-c", "sleep 0.2; head -c 65536 | shasum -a 256"]);
  (sent, child1) = Child.write payload child;
  (line, child2) = Child.expect "\n" 20000 child1;
  _ = Child.wait 5000 child2;
  Test.equal "whole image: all 65536 bytes arrive unchanged through a full pipe"
    "sent {Hex.encode (Sha256.bytes payload)}"
    "{case sent of Ok _ -> "sent" | Err why -> why} {case line of Ok bytes -> String.slice (Utf8.decodeReplace bytes) 0 64 | Err why -> why}".

image = bytesOf "1305000073001000".
imageCrc = case R.frameU image R.maxWordsSdram of Ok (_, _, crc) -> crc | Err _ -> 0.

>! data = bytesOf "1300000073001000";
   manual = band (bxor (R.crc32Word (R.crc32Word 4294967295 19) 1048691) 4294967295) 4294967295;
   framed = R.frameU (bytesOf "aabbcc") 16;
   mismatch = { rom 96 | identityLine = R.ascii "SRID1 isa=rv32im cpu=00000060 mem=00000060 ram=00010000 max=0000ff00 cap=PMXQVHTUICG id=3e4f9e9bc49cc713\n",
                         baud = R.baudForMhz 48.0 };
   (mismatchResult, mismatchAfter) = query mismatch;
   (interruptedResult, _) = query { rom 48 | interrupted = True };
   (legacyResult, _) = query { rom 48 | legacy = True };
   (deadResult, deadAfter) = query { rom 48 | unresponsive = True };
   (retryResult, retryAfter) = upload image { rom 48 | uploadReplies = [R.ascii "ERR TMO\n", R.ascii "OK {R.hex8 imageCrc}\n"] };
   (readbackResult, readbackAfter) = upload image { rom 48 | readbackReplies = [R.ascii "deadbeef\n", R.ascii "{R.hex8 imageCrc}\n"] };
   (rejectedResult, _) = upload image { rom 48 | uploadReplies = [R.ascii "ERR CRC\n", R.ascii "ERR CRC\n"] };
   (noImage, _) = R.startGuarded romOps 20 { rom 48 | guarded = R.ascii "ERR NOIMG\n" };
   (guestOutput, _) = R.startGuarded romOps 20 { rom 48 | guarded = R.ascii "hello from guest\n" };
   Script.exit (Test.run [
     wholeImage Unit,

     Test.equal "crc: the bit-by-bit CRC of two words is the CRC-32 of their bytes" (R.crc32Bytes data) manual,
     Test.that "frame: one word, starts USRU1, payload CRC over the padded image" (case framed of
         Ok (frame, count, crc) -> count == 1 and R.startsWithBytes (R.ascii "USRU1") frame and crc == R.crc32Bytes (bytesOf "aabbcc00")
       | Err _ -> False),
     Test.that "frame: an empty image is refused" (fails "ValueError" "must not be empty" (R.frameU R.noBytes R.maxWordsSdram)),
     Test.that "frame: an image over the loader limit is refused" (fails "ValueError" "loader limit is 4 words" (R.frameU (R.zeros 20) 4)),

     Test.equal "identity: every field of a valid line"
       "SRID1 rv32imc True 48 48 8388608 2097152 PMXQVHTUICG 0123456789abcdef"
       "{ident.protocol} {ident.isa} {R.compressed ident} {ident.cpuMhz} {ident.memMhz} {ident.ramBytes} {ident.maxBytes} {ident.capabilities} {ident.buildId}",
     Test.that "identity: another protocol version is a compatibility fault"
       (fails "CompatibilityError" "unsupported ROM identity protocol" (R.parseIdentity (replace "SRID1" "SRID2" identity48))),
     Test.that "identity: an empty reply" (fails "ProtocolError" "empty" (R.parseIdentity "")),
     Test.that "identity: DONE is not an identity" (fails "ProtocolError" "malformed" (R.parseIdentity "DONE")),
     Test.that "identity: an unknown ISA" (fails "ProtocolError" "unsupported ISA" (R.parseIdentity (replace "isa=rv32imc" "isa=rv64im" identity48))),
     Test.that "identity: a zero clock" (fails "ProtocolError" "invalid clock or memory bounds" (R.parseIdentity (replace "cpu=00000030" "cpu=00000000" identity48))),
     Test.that "identity: a loader limit above the RAM size" (fails "ProtocolError" "invalid clock or memory bounds" (R.parseIdentity (replace "max=00200000" "max=01000000" identity48))),
     Test.that "identity: a short build id" (fails "ProtocolError" "malformed" (R.parseIdentity (replace "id=0123456789abcdef" "id=1234" identity48))),
     Test.that "identity: bytes that are not ASCII" (fails "ProtocolError" "non-ASCII" (R.parseIdentityBytes (bytesOf "53524944ff0a"))),

     Test.that "compatibility: the board its manifest describes, with a 4096-byte image"
       (passes (check { R.anything | imageBytes = Some 4096, manifest = expected manifest })),
     Test.that "compatibility: a manifest that is not ready" (fails "CompatibilityError" "ready=true" (R.expectations (unwrap (J.parse "\{\"ready\": false}")))),
     Test.that "compatibility: ISA" (fails "CompatibilityError" "ISA mismatch" (check { R.anything | isa = Some "rv32im" })),
     Test.that "compatibility: CPU clock" (fails "CompatibilityError" "CPU clock mismatch" (check { R.anything | cpuMhz = Some 96 })),
     Test.that "compatibility: memory clock" (fails "CompatibilityError" "memory clock mismatch" (check { R.anything | memMhz = Some 72 })),
     Test.that "compatibility: RAM size" (fails "CompatibilityError" "RAM size mismatch" (check { R.anything | ramBytes = Some 65536 })),
     Test.that "compatibility: a capability the loader lacks" (fails "CompatibilityError" "lacks required capabilities" (check { R.anything | requiredCaps = "UICGZ" })),
     Test.that "compatibility: build id" (fails "CompatibilityError" "build_id mismatch" (check { R.anything | buildId = Some "fedcba9876543210" })),
     Test.that "compatibility: an image over the loader limit" (fails "CompatibilityError" "exceeding board loader limit" (check { R.anything | imageBytes = Some (ident.maxBytes + 4) })),
     Test.that "compatibility: the capabilities of the P and the U protocol"
       (passes (check { R.anything | cpuMhz = Some 48, requiredCaps = "PH" }) and passes (check { R.anything | cpuMhz = Some 48, requiredCaps = "UICG" })),

     Test.equal "discovery: a named port is used as it is" (Ok "/dev/cu.usbserial-explicit") (R.discoverPort "/dev/cu.usbserial-explicit" []),
     Test.equal "discovery: auto with one candidate" (Ok "/dev/cu.usbserial-1") (R.discoverPort "auto" ["/dev/cu.usbserial-1"]),
     Test.that "discovery: auto with none" (fails "PortDiscoveryError" "no serial ports" (R.discoverPort "auto" [])),
     Test.that "discovery: auto with two" (fails "PortDiscoveryError" "multiple candidate serial ports" (R.discoverPort "auto" ["/dev/cu.usbserial-1", "/dev/cu.usbserial-2"])),

     Test.that "query: an interrupted upload is recovered on the same port" (case interruptedResult of Ok identity -> identity.cpuMhz == 48 | Err _ -> False),
     Test.that "query: an old ROM that answers T but not I" (fails "LegacyRomError" "ignored 'I'" legacyResult),
     Test.that "query: a board at 96 MHz asked at 48 MHz is named" (fails "CompatibilityError" "responded at 96 MHz" mismatchResult),
     Test.equal "query: the expected baud rate is put back after the search" (R.baudForMhz 48.0) mismatchAfter.baud,
     Test.that "query: a silent board" (fails "BoardNotRespondingError" "no response" deadResult),
     Test.equal "query: a silent board was tried at every other candidate clock, then put back"
       (List.concat [List.map (fn c -> R.baudForMhz (F64.ofInt c)) (List.filter (fn c -> c != 48) R.candidateClocksMhz), [R.baudForMhz 48.0]])
       (L.reverse deadAfter.bauds),

     Test.equal "upload: a timeout on the first attempt, accepted on the second" (Ok imageCrc) (faultless retryResult),
     Test.equal "upload: the second attempt follows a Ctrl-C" 3 (List.len (List.filter (fn sent -> R.same sent (Bytes.putU8 3) or R.startsWithBytes (R.ascii "U") sent) retryAfter.tx)),
     Test.equal "upload: a bad readback on the first attempt, accepted on the second" (Ok imageCrc) (faultless readbackResult),
     Test.equal "upload: the bad readback made it send the image again" 2 (List.len (List.filter (fn sent -> R.startsWithBytes (R.ascii "U") sent) readbackAfter.tx)),
     Test.that "upload: an error on every attempt" (fails "UploadError" "ERR CRC" rejectedResult),
     Test.that "guarded start: ERR NOIMG" (fails "UploadError" "ERR NOIMG" noImage),
     Test.equal "guarded start: the program's first output is handed on" (Ok "hello from guest\n") (case guestOutput of Ok bytes -> Ok (Utf8.decodeReplace bytes) | Err fault -> Err (R.what fault)),

     Test.equal "stackless ROM: bootrom.hex has no load from sp" [] (stackLoads "bootrom.hex"),
     Test.equal "stackless ROM: bootrom-sdram.hex has no load from sp" [] (stackLoads "bootrom-sdram.hex")]).

faultless result = case result of Ok value -> Ok value | Err fault -> Err (R.what fault).
