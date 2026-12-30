# Intent: the SimpleRisc boot ROM's host side, as a library: the identity line ('I'), the
# framed upload with CRC-32 and timeouts ('U', 'C', 'G'), the checks that a board is the one
# a program or a build manifest expects, and serial port discovery. run_program.sol uses it
# on a real port; test_upload.sol uses it on a scripted ROM.
#
#   R = use "rom_protocol".
#
# A failure is a `Fault` value, never a panic, so a caller that holds a port can stop the
# program and close the port before it reports. The kinds are the ones callers tell apart:
#   Protocol       the ROM said something this protocol does not allow
#   Legacy         the ROM answers 'T' but not 'I': an older ROM without 'I'/'U'/'C'/'G'
#   NotResponding  nothing came back
#   Compatibility  the board is not the one expected (ISA, clocks, memory, build, size)
#   Upload         a 'U' upload, its 'C' readback or the guarded start 'G' failed
#   PortDiscovery  no serial port, or more than one, and none was named
#   Invalid        the caller's own input (an empty or oversized image)
#   Link           the port itself failed
#
# The protocol functions do not know what they talk to. They take a transport: a record of
# functions over some link value `t`, each handing the link back.
#   write      : Bytes -> t -> (Result Unit String, t)
#   readUntil  : (Bytes -> Bool) -> Int -> t -> (Result Bytes String, t)
#                what arrived once the test holds or the milliseconds ran out
#   drain      : Int -> Int -> t -> (Result Bytes String, t)
#                what arrives until the line is quiet for the first span, at most the second
#   canSetBaud : Bool
#   setBaud    : Int -> t -> (Result Unit String, t)
# `portOps` is the transport of a Sol `Serial` port. Sol cannot change an open port's baud
# rate, and closing the Tang Nano's bridge while the FPGA sends wedges it, so on a real port
# `queryIdentity` does not try the other clocks: a board at another clock is reported as
# not responding, without the clock it does answer at.
unsafe program.
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Ord = use "std/order".

Fault = Type (Protocol String | Legacy String | NotResponding String | Compatibility String
            | Upload String | PortDiscovery String | Invalid String | Link String).

kind fault = case fault of
    Protocol _ -> "ProtocolError" | Legacy _ -> "LegacyRomError" | NotResponding _ -> "BoardNotRespondingError"
  | Compatibility _ -> "CompatibilityError" | Upload _ -> "UploadError" | PortDiscovery _ -> "PortDiscoveryError"
  | Invalid _ -> "ValueError" | Link _ -> "LinkError".
what fault = case fault of
    Protocol m -> m | Legacy m -> m | NotResponding m -> m | Compatibility m -> m
  | Upload m -> m | PortDiscovery m -> m | Invalid m -> m | Link m -> m.

sridVersion = "SRID1".
sru1Magic = 827675219.            # "SRU1" read as a little-endian word
maxWordsSdram = 524288.           # 2 MiB / 4
maxWordsBram = 16320.             # (64 KiB - 256 B) / 4
candidateClocksMhz = [48, 96, 72, 54, 66, 27].

# --- bytes ---
ascii text = unwrap (Utf8.encode text).
zeros n = unwrap (Hex.decode (String.repeat n "00")).
noBytes = zeros 0.
same a b = Hex.encode a == Hex.encode b.
startsWithBytes prefix bytes = case Bytes.slice 0 (Bytes.len prefix) bytes of Ok head -> same head prefix | Err _ -> False.
endsWithBytes suffix bytes = case Bytes.slice (Bytes.len bytes - Bytes.len suffix) (Bytes.len suffix) bytes of Ok tail -> same tail suffix | Err _ -> False.
hasLineEnd bytes = Bytes.contains (Bytes.putU8 10) bytes.

hexDigit n = String.slice "0123456789abcdef" n (n + 1).
hex8 n = String.join "" (List.map (fn k -> hexDigit ((n / (16 ^ k)) % 16)) [7, 6, 5, 4, 3, 2, 1, 0]).

# A text or a reply as an error message shows it: in quotes, with what does not print escaped.
shown code =
  if code == 92 then "\\\\" else if code == 39 then "\\'" else if code == 10 then "\\n"
  else if code == 13 then "\\r" else if code == 9 then "\\t"
  else if code < 32 or code >= 127 then "\\x{hexDigit (code / 16)}{hexDigit (code % 16)}"
  else Str.fromCodes [code].
quoted text = "'{String.join "" (List.map (fn i -> shown (String.at text i)) (L.takeWhile (fn i -> i < String.len text) (List.range 0 (String.len text))))}'".
quotedBytes bytes = "b'{String.join "" (List.map shown (Bytes.toList bytes))}'".

# The lines of a reply as byte lists, each without the blanks around it, empty ones left out.
blank code = code == 32 or (code >= 9 and code <= 13).
stripped codes = L.reverse (L.dropWhile blank (L.reverse (L.dropWhile blank codes))).
replyLines bytes = case List.fold (fn state code -> case state of (line, done) ->
      if code == 10 or code == 13 then ([], L.reverse line :: done) else (code :: line, done)) ([], []) (Bytes.toList bytes) of
  (line, done) -> List.filter (fn l -> l != []) (List.map stripped (L.reverse (L.reverse line :: done))).
lastOf items = case L.reverse items of [] -> [] | x :: _ -> x.
lastLine bytes = unwrap (Bytes.fromList (lastOf (replyLines bytes))).
textOf codes = Str.fromCodes codes.

# --- CRC-32 and the upload frame ---
# One step of the IEEE 802.3 CRC-32 over a 32-bit little-endian word, bit by bit, as the
# ROM computes it.
crc32Word crc word = List.fold (fn c _ -> bxor (BITSHIFTR c 1) (if band c 1 == 1 then 3988292384 else 0))
  (bxor crc (band word 4294967295)) (List.range 1 32).
crc32Bytes bytes = Bytes.crc32 bytes.

# An image with zero bytes added up to a whole 32-bit word.
padImage image = Bytes.concat [image, zeros ((0 - Bytes.len image) % 4)].

# The 'U' frame of an image: 'U', "SRU1", the word count, the header's CRC, the words and
# their CRC. Answers the frame, the word count and the payload CRC.
frameU image maxWords =
  padded = padImage image;
  count = Bytes.len padded / 4;
  header = Bytes.concat [Bytes.putU32le sru1Magic, Bytes.putU32le count];
  payloadCrc = crc32Bytes padded;
  if count == 0 then Err (Invalid "program image must not be empty")
  else if count > maxWords then Err (Invalid "program is {count} words ({Bytes.len padded} bytes); loader limit is {maxWords} words ({maxWords * 4} bytes)")
  else Ok (Bytes.concat [ascii "U", header, Bytes.putU32le (crc32Bytes header), padded, Bytes.putU32le payloadCrc], count, payloadCrc).

# --- the identity line ---
madeOf allowed text = String.len text > 0 and
  List.all (fn i -> String.contains (String.slice text i (i + 1)) allowed) (L.takeWhile (fn i -> i < String.len text) (List.range 0 (String.len text))).
lowerHex = "0123456789abcdef".
digits = "0123456789".
hexValue text = List.fold (fn total i -> total * 16 + String.indexOf (String.slice text i (i + 1)) lowerHex) 0
  (L.takeWhile (fn i -> i < String.len text) (List.range 0 (String.len text))).

# The value of `name=value` when the word has that name and the value is made of `allowed`,
# with exactly `size` characters when size is not 0.
field name allowed size word =
  value = String.slice word (String.len name + 1) (String.len word);
  if String.startsWith "{name}=" word and madeOf allowed value and (size == 0 or String.len value == size) then Some value else None.

# The line "SRID1 isa=... cpu=... mem=... ram=... max=... cap=... id=..." as an identity:
# { protocol, isa, cpuMhz, memMhz, ramBytes, maxBytes, capabilities, buildId, raw }. The line
# taken is the last one that starts with SRID, else the last line.
parseIdentity text =
  lines = List.filter (fn l -> l != "") (List.map String.trim (String.lines (String.replace "\r" "\n" text)));
  srid = List.filter (fn l -> String.startsWith "SRID" l) lines;
  target = if srid != [] then lastText srid else lastText lines;
  words = String.words target;
  version = case words of [] -> "" | w :: _ -> w;
  versionOk = String.startsWith "SRID" version and madeOf digits (String.slice version 4 (String.len version));
  otherVersion = Err (Compatibility "unsupported ROM identity protocol {quoted version}; expected {quoted sridVersion}");
  malformed = if String.startsWith "SRID" target and not (String.startsWith "{sridVersion} " target) then otherVersion
              else Err (Protocol "malformed ROM identity reply: {quoted target}");
  if target == "" then Err (Protocol "empty ROM identity reply")
  else case words of
      [_, isaWord, cpuWord, memWord, ramWord, maxWord, capWord, idWord] ->
        (case (field "isa" "abcdefghijklmnopqrstuvwxyz0123456789_" 0 isaWord, field "cpu" lowerHex 8 cpuWord, field "mem" lowerHex 8 memWord,
               field "ram" lowerHex 8 ramWord, field "max" lowerHex 8 maxWord, field "cap" "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" 0 capWord,
               field "id" lowerHex 16 idWord) of
            (Some isa, Some cpu, Some mem, Some ram, Some most, Some cap, Some id) ->
              if not versionOk then malformed
              else if version != sridVersion then otherVersion
              else if isa != "rv32im" and isa != "rv32imc" then Err (Protocol "unsupported ISA {quoted isa} in ROM identity reply: {quoted target}")
              else if hexValue cpu <= 0 or hexValue mem <= 0 or hexValue ram <= 0 or hexValue most <= 0 or hexValue most > hexValue ram
                then Err (Protocol "invalid clock or memory bounds in ROM identity reply: {quoted target}")
              else Ok { protocol = version, isa = isa, cpuMhz = hexValue cpu, memMhz = hexValue mem, ramBytes = hexValue ram,
                        maxBytes = hexValue most, capabilities = cap, buildId = id, raw = target }
          | _ -> malformed)
    | _ -> malformed.
lastText items = case L.reverse items of [] -> "" | x :: _ -> x.

# The same for a reply as it came off the port.
parseIdentityBytes bytes =
  if List.any (fn code -> code >= 128) (Bytes.toList bytes) then Err (Protocol "non-ASCII bytes in ROM identity reply: {quotedBytes bytes}")
  else parseIdentity (textOf (Bytes.toList bytes)).

compressed identity = identity.isa == "rv32imc".

# --- what a build manifest expects ---
member name doc = case J.get name doc of Ok value -> Some value | Err _ -> None.
isNull value = J.render value == "null".
objectOr value = case value of Some v -> (if isNull v then J.JObj [] else v) | None -> J.JObj [].

# A manifest number as an Int (a fraction is cut off); null or absent is "not stated".
wholeOf name value = case value of
    None -> Ok None
  | Some v -> if isNull v then Ok None else (case J.num v of
        Ok n -> Ok (Some n)
      | Err _ -> (case J.real v of
            Ok text -> (case Try.parseF64 text of Ok x -> Ok (Some (Num.floor x)) | Err _ -> Err (Compatibility "build manifest {name} is not a number"))
          | Err _ -> Err (Compatibility "build manifest {name} is not a number"))).
textOr value = case value of None -> None | Some v -> (case J.text v of Ok t -> (if t == "" then None else Some t) | Err _ -> None).
# The first when the manifest has the key at all, else the second.
stated first second = case first of Some v -> Some v | None -> second.

# What a parsed build-manifest.json expects of the board:
# { isa, cpuMhz, memMhz, ramBytes, maxBytes, buildId }, each an Option.
expectations doc =
  ready = case member "ready" doc of Some v -> J.render v == "true" | None -> False;
  config = objectOr (member "configuration" doc);
  rom = objectOr (member "rom_identity" doc);
  isa = case textOr (member "isa" rom) of
      Some t -> Some t
    | None -> (case member "compressed" config of
          None -> None
        | Some v -> (if J.render v == "true" then Some "rv32imc" else if J.render v == "false" or isNull v then Some "rv32im" else Some "rv32imc"));
  if not ready then Err (Compatibility "build manifest is not marked ready=true")
  else case (wholeOf "cpu_mhz" (stated (member "cpu_mhz" rom) (member "cpu_mhz" config)),
             wholeOf "mem_mhz" (stated (member "mem_mhz" rom) (member "memory_mhz" config)),
             wholeOf "ram_bytes" (stated (member "ram_bytes" rom) (member "ram_bytes" config)),
             wholeOf "max_bytes" (member "max_bytes" rom)) of
      (Ok cpu, Ok mem, Ok ram, Ok most) -> Ok { isa = isa, cpuMhz = cpu, memMhz = mem, ramBytes = ram, maxBytes = most, buildId = textOr (member "build_id" rom) }
    | (Err f, _, _, _) -> Err f | (_, Err f, _, _) -> Err f | (_, _, Err f, _) -> Err f | (_, _, _, Err f) -> Err f.

# The same from a manifest file.
manifestExpectations path = case Try.readPath path of
    Err _ -> Err (Compatibility "build manifest does not exist: {path}")
  | Ok text -> (case J.parse text of
        Err why -> Err (Compatibility "unreadable build manifest {path}: {why}")
      | Ok doc -> expectations doc).

# --- is this the board that is expected ---
# What `checkCompatibility` holds a board to; a caller states what it knows:
#   R.checkCompatibility identity { R.anything | cpuMhz = Some 48, imageBytes = Some 4096 }
# `manifest` is an `expectations` record; what the caller states itself wins over it.
anything = { isa = None, compressed = None, cpuMhz = None, memMhz = None, ramBytes = None, maxBytes = None,
             imageBytes = None, requiredCaps = "UICG", buildId = None, manifest = None }.

either first second = case first of Some v -> Some v | None -> second.
differs stated value = case stated of Some v -> v != value | None -> False.
valueOf stated = case stated of Some v -> v | None -> 0.

checkCompatibility identity want =
  wantIsa0 = either want.isa (case want.manifest of Some m -> m.isa | None -> None);
  wantIsa = either wantIsa0 (case want.compressed of Some c -> Some (if c then "rv32imc" else "rv32im") | None -> None);
  wantCpu = either want.cpuMhz (case want.manifest of Some m -> m.cpuMhz | None -> None);
  wantMem = either want.memMhz (case want.manifest of Some m -> m.memMhz | None -> None);
  wantRam = either want.ramBytes (case want.manifest of Some m -> m.ramBytes | None -> None);
  wantMost = either want.maxBytes (case want.manifest of Some m -> m.maxBytes | None -> None);
  wantBuild = either want.buildId (case want.manifest of Some m -> m.buildId | None -> None);
  missing = String.join "" (List.filter (fn c -> not (String.contains c identity.capabilities))
    (List.map (fn i -> String.slice want.requiredCaps i (i + 1)) (L.takeWhile (fn i -> i < String.len want.requiredCaps) (List.range 0 (String.len want.requiredCaps)))));
  padded = case want.imageBytes of Some n -> (if n > 0 then n + (0 - n) % 4 else 0) | None -> 0;
  if identity.protocol != sridVersion then Err (Compatibility "unsupported ROM protocol {quoted identity.protocol}; expected {quoted sridVersion}")
  else if differs wantIsa identity.isa then Err (Compatibility "board ISA mismatch: board reports {identity.isa}, expected {textValue wantIsa}")
  else if differs wantCpu identity.cpuMhz then Err (Compatibility "CPU clock mismatch: board reports {identity.cpuMhz} MHz, expected {valueOf wantCpu} MHz")
  else if differs wantMem identity.memMhz then Err (Compatibility "memory clock mismatch: board reports {identity.memMhz} MHz, expected {valueOf wantMem} MHz")
  else if differs wantRam identity.ramBytes then Err (Compatibility "RAM size mismatch: board reports {identity.ramBytes} bytes, expected {valueOf wantRam} bytes")
  else if differs wantMost identity.maxBytes then Err (Compatibility "loader max image size mismatch: board reports {identity.maxBytes} bytes, expected {valueOf wantMost} bytes")
  else if missing != "" then Err (Compatibility "board loader lacks required capabilities {quoted missing} (reported cap={quoted identity.capabilities})")
  else if differs (lowered wantBuild) (String.lower identity.buildId) then Err (Compatibility "bitstream build_id mismatch: board reports id={identity.buildId}, expected id={textValue wantBuild}")
  else if want.imageBytes != None and padded <= 0 then Err (Compatibility "program image is empty (0 bytes)")
  else if padded > identity.maxBytes then Err (Compatibility "program image is {padded} bytes, exceeding board loader limit of {identity.maxBytes} bytes")
  else Ok identity.
textValue stated = case stated of Some t -> t | None -> "".
lowered stated = case stated of Some t -> Some (String.lower t) | None -> None.

# --- which port ---
# The serial ports a board's bridge shows as, in order.
candidatePorts _ = case Proc.runNow (ProcessSpec ["sh", "-c", "ls /dev/cu.usbserial-* 2>/dev/null"] "" [] "" 0) of
    Ok (ProcessResult _ out _) -> L.sortWith (fn a b -> if a < b then Ord.Less else if a == b then Ord.Equal else Ord.Greater) (List.filter (fn l -> l != "") (String.lines out))
  | Err _ -> [].

# The port to use: the one named, else the only candidate. With several candidates and none
# named it refuses, so nothing probes a device that is not the board.
discoverPort named candidates =
  if named != "" and named != "auto" then Ok named
  else case candidates of
      [] -> Err (PortDiscovery "no serial ports matching '/dev/cu.usbserial-*' found; pass --port explicitly")
    | [one] -> Ok one
    | _ -> Err (PortDiscovery "multiple candidate serial ports found ({String.join ", " candidates}); pass --port explicitly to avoid probing unrelated devices").

# The UART baud rate of a core clock in MHz: the ROM spends 868 clock cycles on a bit.
baudForMhz : F64 -> Int .
baudForMhz mhz = Num.round (mhz * 1000000.0 / 868.0).

# A clock as a message shows it: 48 for 48.0, 67.5 as it is.
clockText : F64 -> String .
clockText mhz = if F64.ofInt (Num.round mhz) == mhz then "{Num.round mhz}" else F64.str mhz.

# --- steps over a transport ---
# Each step answers (Result value Fault, link); `after` runs the next one when a step worked.
after step next = case step of (Ok value, t) -> next value t | (Err fault, t) -> (Err fault, t).
onLink step = case step of (Ok value, t) -> (Ok value, t) | (Err why, t) -> (Err (Link why), t).

# One 'I' and its reply: (True, reply) for an identity line.
askIdentity ops probeMs t = after (onLink (ops.write (ascii "I") t)) (fn _ t1 ->
  after (onLink (ops.readUntil hasLineEnd probeMs t1)) (fn reply t2 ->
    (Ok (Bytes.contains (ascii "SRID") reply and hasLineEnd reply, reply), t2))).

# Ask the ROM at the port's present baud rate what it is: Ctrl-C to stop whatever runs, 'I'
# (once more after an ERR, which is how an interrupted upload answers), then 'T' when 'I'
# brought nothing. Answers ("srid", line), ("malformed", reply), ("legacy", reply) for a ROM
# that only knows 'T', or ("none", what came).
probeOnce ops probeMs recoveryMs t = after (onLink (ops.write (Bytes.putU8 3) t)) (fn _ t1 ->
  after (if recoveryMs > 0 then onLink (ops.drain recoveryMs (max (recoveryMs * 3) 200) t1) else (Ok noBytes, t1)) (fn _ t2 ->
    after (askIdentity ops probeMs t2) (fn first t3 -> case first of (found, reply) ->
      if found then (Ok ("srid", reply), t3)
      else if Bytes.contains (ascii "ERR") reply then
        after (onLink (ops.drain 30 150 t3)) (fn _ t4 ->
          after (askIdentity ops probeMs t4) (fn second t5 -> case second of (found2, reply2) ->
            if found2 then (Ok ("srid", reply2), t5)
            else if Bytes.contains (ascii "ERR") reply2 then after (onLink (ops.drain 30 150 t5)) (fn _ t6 -> askLegacy ops probeMs reply2 t6)
            else askLegacy ops probeMs reply2 t5))
      else askLegacy ops probeMs reply t3))).

askLegacy ops probeMs reply t =
  if replyLines reply != [] then (Ok ("malformed", reply), t)
  else after (onLink (ops.write (ascii "T") t)) (fn _ t1 ->
    after (onLink (ops.readUntil (fn b -> endsWithBytes (ascii "DONE") b or hasLineEnd b) probeMs t1)) (fn answer t2 ->
      if Bytes.contains (ascii "DONE") answer then (Ok ("legacy", answer), t2) else (Ok ("none", Bytes.concat [reply, answer]), t2))).

max a b = if a > b then a else b.

# Find the ROM and read its identity without closing the port. `expectedMhz` is the clock
# the port's baud rate was set for, as Some, or None. When the board is silent and the
# transport can change its baud rate, the other candidate clocks are tried so the failure
# can name the clock the board does answer at; the expected rate is put back either way.
queryIdentity ops expectedMhz candidates probeMs recoveryMs t0 =
  after (probeOnce ops probeMs recoveryMs t0) (fn probe t1 -> case probe of (found, raw) ->
    if found == "srid" or found == "malformed" then (parseIdentityBytes raw, t1)
    else if found == "legacy" then (Err (Legacy "board responded 'DONE' to 'T' but ignored 'I'; flashed bitstream contains an older boot ROM without 'I'/'U'/'C'/'G'"), t1)
    else case expectedMhz of
        None -> (Err (NotResponding "no response from boot ROM on UART (checked expected baud)"), t1)
      | Some mhz ->
          (silent = Err (NotResponding "no response from boot ROM on UART (checked expected baud {clockText mhz} MHz and candidates [{String.join ", " (List.map (fn c -> "{c}") candidates)}])");
           if not ops.canSetBaud then (Err (NotResponding "no response from boot ROM on UART at {clockText mhz} MHz (the other clocks were not tried: this port cannot change its baud rate while open)"), t1)
           else case List.fold (fn state cand -> case state of (outcome, t) ->
                 if outcome != None or F64.ofInt cand == mhz then (outcome, t)
                 else (case tryClock ops mhz cand probeMs recoveryMs t of (found2, t2) -> (found2, t2))) (None, t1) candidates of
               (Some fault, t3) -> (Err fault, t3)
             | (None, t3) -> after (onLink (ops.setBaud (baudForMhz mhz) t3)) (fn _ t4 -> (silent, t4)))).

# One candidate clock: Some fault when the board answers there (or the port fails).
tryClock ops mhz cand probeMs recoveryMs t =
  case after (onLink (ops.setBaud (baudForMhz (F64.ofInt cand)) t)) (fn _ t1 -> probeOnce ops probeMs recoveryMs t1) of
      (Err fault, t2) -> (Some fault, t2)
    | (Ok (found, raw), t2) ->
        if found == "srid" then (case onLink (ops.setBaud (baudForMhz mhz) t2) of
            (Err fault, t3) -> (Some fault, t3)
          | (Ok _, t3) -> (case parseIdentityBytes raw of
                Err fault -> (Some fault, t3)
              | Ok identity -> (Some (Compatibility "UART clock mismatch: board did not respond at {clockText mhz} MHz, but responded at {cand} MHz with {quoted identity.raw}"), t3)))
        else if found == "legacy" then (case onLink (ops.setBaud (baudForMhz mhz) t2) of
            (Err fault, t3) -> (Some fault, t3)
          | (Ok _, t3) -> (Some (Legacy "UART clock and ROM mismatch: board did not respond at {clockText mhz} MHz, and responded 'DONE' to 'T' (legacy ROM without 'I') at {cand} MHz"), t3))
        else (None, t2).

# One upload attempt: (Some crc, "") when the ROM took the image, else (None, why).
attempt ops frame expectedCrc verify timeoutMs t =
  expectedOk = ascii "OK {hex8 expectedCrc}";
  after (onLink (ops.write frame t)) (fn _ t1 ->
    after (onLink (ops.readUntil hasLineEnd timeoutMs t1)) (fn reply t2 ->
      (line = lastLine reply;
       if same line expectedOk then (
         if not verify then (Ok (Some expectedCrc, ""), t2)
         else after (onLink (ops.write (ascii "C") t2)) (fn _ t3 ->
           after (onLink (ops.readUntil hasLineEnd timeoutMs t3)) (fn check t4 ->
             if same (lastLine check) (ascii (hex8 expectedCrc)) then (Ok (Some expectedCrc, ""), t4)
             else (Ok (None, "readback 'C' CRC mismatch: got {quotedBytes (lastLine check)}, expected '{hex8 expectedCrc}'"), t4))))
       else if startsWithBytes (ascii "OK ") line then (Ok (None, "upload CRC mismatch in ROM ack: got {quoted (textOf (Bytes.toList line))}, expected {quoted "OK {hex8 expectedCrc}"}"), t2)
       else if startsWithBytes (ascii "ERR") line then (Ok (None, "ROM rejected upload with {textOf (Bytes.toList line)}"), t2)
       else if Bytes.len reply == 0 then (Ok (None, "timed out waiting for ROM upload acknowledgement"), t2)
       else (Ok (None, "unexpected ROM upload reply: {quotedBytes reply}"), t2)))).

# Upload an image with 'U': header and payload CRC-32, then (with `verify`) the ROM's own
# CRC of what it stored, read back with 'C'. A failed attempt is tried again up to `retries`
# more times, after a Ctrl-C and a pause for the ROM to come back. Answers the payload CRC.
uploadImage ops image maxWords verify retries timeoutMs recoveryMs t0 = case frameU image maxWords of
    Err fault -> (Err fault, t0)
  | Ok (frame, _, expectedCrc) ->
      (case List.fold (fn state n -> case state of (outcome, lastError, t) ->
           if outcome != None then (outcome, lastError, t)
           else (case after (if n > 0 then after (onLink (ops.write (Bytes.putU8 3) t)) (fn _ t1 -> onLink (ops.drain recoveryMs (max (recoveryMs * 3) 300) t1)) else (Ok noBytes, t))
                        (fn _ t2 -> attempt ops frame expectedCrc verify timeoutMs t2) of
               (Err fault, t3) -> (Some (Err fault), lastError, t3)
             | (Ok (Some crc, _), t3) -> (Some (Ok crc), lastError, t3)
             | (Ok (None, why), t3) -> (None, why, t3))) (None, "no response", t0) (L.takeWhile (fn n -> n <= retries) (List.range 0 retries)) of
         (Some outcome, _, t4) -> (outcome, t4)
       | (None, lastError, t4) -> (Err (Upload lastError), t4)).

# Start the verified image with 'G' and listen for `windowMs`: the ROM answers ERR NOIMG when
# it holds no verified image. Answers what the program already sent in that time.
startGuarded ops windowMs t = after (onLink (ops.write (ascii "G") t)) (fn _ t1 ->
  if windowMs <= 0 then (Ok noBytes, t1)
  else after (onLink (ops.readUntil (fn b -> startsWithBytes (ascii "ERR") b and hasLineEnd b) windowMs t1)) (fn initial t2 ->
    if startsWithBytes (ascii "ERR NOIMG") initial then (Err (Upload "ROM refused guarded execution ('G'): ERR NOIMG"), t2)
    else (Ok initial, t2))).

# --- a real port ---
# What arrives until `done` holds for all of it or the time is up.
gather : unsafe (Bytes -> Bool) -> Int -> Bytes -> Serial -> (Result Bytes String, Serial) .
gather done deadline got port =
  now = Sys.uptimeMs Unit;
  if now >= deadline then (Ok got, port)
  else case Serial.read 4096 (if deadline - now < 20 then deadline - now else 20) port of
      (Err why, port2) -> (Err why, port2)
    | (Ok chunk, port2) ->
        (grown = Bytes.concat [got, chunk];
         if Bytes.len chunk > 0 and done grown then (Ok grown, port2) else gather done deadline grown port2).

# What arrives until nothing has come for `quietMs`, or `maxMs` have passed.
settle : unsafe Int -> Int -> Int -> Bytes -> Serial -> (Result Bytes String, Serial) .
settle quietMs end lastHeard got port =
  now = Sys.uptimeMs Unit;
  left = quietMs - (now - lastHeard);
  if now >= end or left <= 0 then (Ok got, port)
  else case Serial.read 4096 (if left < 20 then left else 20) port of
      (Err why, port2) -> (Err why, port2)
    | (Ok chunk, port2) ->
        if Bytes.len chunk > 0 then settle quietMs end (Sys.uptimeMs Unit) (Bytes.concat [got, chunk]) port2
        else settle quietMs end lastHeard got port2.

portOps = {
  write = fn bytes port -> Serial.write bytes port,
  readUntil = fn done ms port -> gather done (Sys.uptimeMs Unit + ms) noBytes port,
  drain = fn quietMs maxMs port -> (now = Sys.uptimeMs Unit; settle quietMs (now + maxMs) now noBytes port),
  canSetBaud = False,
  setBaud = fn baud port -> (Err "Sol cannot change the baud rate of an open port", port) }.
