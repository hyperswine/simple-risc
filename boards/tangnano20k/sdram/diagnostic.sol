# Intent: the output diagnostic's knowledge, as a library for diagnose_output.sol and its
# tests: what the workload guest must print and leave in memory (worked out here, apart
# from the C source), how a raw memory readback is framed, and the two board procedures
# (upload probes that never execute a byte; workload guest then signature reporter) written
# over any transport with rom_protocol.sol's `ops`, so a scripted ROM can stand in for a board.
unsafe program.
R = use "../rom_protocol".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Ord = use "std/order".

mask = 4294967295.
outputBytes = 4096.
dataWords = 32768.
upTo count = L.takeWhile (fn i -> i < count) (List.range 0 count).

# --- the host oracle ---
# The digest the guest leaves: a xorshift fills 32768 words, then a rotate-xor-add walks
# them in steps of 17. (28913 is 17's inverse modulo 32768: word j is the one visited at
# step j * 28913, which puts the words in visiting order without indexing a list.)
reference _ =
  filled = case List.fold (fn state i -> case state of (x, words) ->
      (a = bxor x (band (x * 8192) mask); b = bxor a (BITSHIFTR a 17); c = bxor b (band (b * 32) mask);
       (c, ((i * 28913) % dataWords, bxor c (band (i * 2654435769) mask)) :: words))) (305419896, []) (upTo dataWords) of (_, words) -> words;
  visited = L.sortWith (fn a b -> case (a, b) of ((i, _), (j, _)) -> if i < j then Ord.Less else if i == j then Ord.Equal else Ord.Greater) filled;
  List.fold (fn digest pair -> case pair of (_, word) -> band (bxor (band (digest * 32) mask + digest / 134217728) word + 2135587861) mask) 324508639 visited.

silent mode = mode == "silent".
# What the signature reporter prints for a workload of this mode.
expectedSignature mode digest = R.ascii "SIGNATURE {String.join " " (List.map R.hex8 [1398034993, digest, bxor digest mask, dataWords, if silent mode then 0 else outputBytes, 2])}\nDONE".
# What the workload guest prints.
expectedOutput mode = Bytes.concat [if silent mode then R.noBytes else unwrap (Bytes.fromList (List.map (fn i -> 33 + (i * 17) % 90) (upTo outputBytes))), R.ascii "DONE"].

# --- raw readback ---
# The lines of a reply as Python's bytes.splitlines gives them: ended by \n, \r or \r\n, and
# no empty last line after a final line end.
replyLines reply =
  text = String.replace "\r" "\n" (String.replace "\r\n" "\n" (Str.fromCodes (Bytes.toList reply)));
  case L.reverse (Str.split "\n" text) of "" :: rest -> L.reverse rest | all -> L.reverse all.

# The memory a 'D' reply shows: a count line, one line of eight lowercase hex digits for each
# word, then END. Anything else is refused.
parseRawReadback reply words =
  lines = replyLines reply;
  body = List.take words (List.drop 1 lines);
  if List.len lines != words + 2 or L.last lines != Some "END" or L.head lines != Some (R.hex8 words) then Err "raw readback count/footer mismatch"
  else if List.any (fn word -> String.len word != 8 or not (R.madeOf R.lowerHex word)) body then Err "raw readback word is not eight lowercase hex digits"
  else Ok (Bytes.concat (List.map (fn word -> Bytes.putU32le (R.hexValue word)) body)).

# --- upload probes ---
patterns = ["zero", "ones", "sequence"].
probeSizes = [1, 16, 128, 512].
patternImage pattern words = unwrap (Bytes.fromList (List.map (fn i -> if pattern == "zero" then 0 else if pattern == "ones" then 255 else (i * 73 + 19) % 256) (upTo (words * 4)))).
wordAt i image = case Bytes.u32le (4 * i) image of Some word -> word | None -> 0.
fourAt i image = case Bytes.slice (4 * i) 4 image of Ok four -> Hex.encode four | Err _ -> "".

# Bytes as text the way Python's decode('ascii', 'backslashreplace') shows them.
shown bytes = String.join "" (List.map (fn code -> if code < 128 then Str.fromCodes [code] else "\\x{R.hexDigit (code / 16)}{R.hexDigit (code % 16)}") (Bytes.toList bytes)).
trimmed bytes = shown (unwrap (Bytes.fromList (R.stripped (Bytes.toList bytes)))).
truth flag = if flag then "True" else "False".
flagOf key entry = case J.get key entry of Ok value -> J.render value == "true" | Err _ -> False.
textOf key entry = case J.get key entry of Ok value -> (case J.text value of Ok text -> text | Err _ -> "") | Err _ -> "".

# One byte asked of the ROM and the reply up to `done`: (Ok reply | Err why, link).
asked ops command done timeoutMs t = case ops.write (R.ascii command) t of
    (Err why, t1) -> (Err why, t1)
  | (Ok _, t1) -> ops.readUntil done timeoutMs t1.

# The 'V' and 'D' part of a probe: the ROM's XOR of the stored words, then every word.
rawPart ops timeoutMs words image entry t = case asked ops "V" R.hasLineEnd timeoutMs t of
    (Err why, t1) -> (Err (R.Link why, entry), t1)
  | (Ok xorReply, t1) -> (
      expectedXor = R.hex8 (List.fold (fn sum i -> bxor sum (wordAt i image)) 0 (upTo words));
      entry1 = J.set "expected_xor" (J.JStr expectedXor) (J.set "xor_readback" (J.JStr (trimmed xorReply)) entry);
      case asked ops "D" (fn b -> R.endsWithBytes (R.ascii "END\n") b) timeoutMs t1 of
          (Err why, t2) -> (Err (R.Link why, entry1), t2)
        | (Ok rawReply, t2) -> (
            entry2 = J.set "raw_reply" (J.JStr (shown rawReply)) entry1;
            case parseRawReadback rawReply words of
                Err why -> (Err (R.Invalid why, entry2), t2)
              | Ok actual -> (
                  matches = R.same actual image;
                  differing = List.filter (fn i -> fourAt i actual != fourAt i image) (upTo words);
                  (Ok (List.fold (fn doc pair -> case pair of (key, value) -> J.set key value doc) entry2 [
                    ("raw_matches", J.JBool matches), ("host_crc_of_raw", J.JStr (R.hex8 (Bytes.crc32 actual))),
                    ("raw_word_mismatches", J.JArr (List.map (fn i -> J.JObj [("index", J.JNum i), ("expected", J.JStr (fourAt i image)), ("actual", J.JStr (fourAt i actual))]) differing)),
                    ("passed", J.JBool (flagOf "passed" entry2 and matches and trimmed xorReply == expectedXor))]), t2)))).

# One probe: upload without the ROM's own readback check, then ask for the CRC of what is
# stored three times (and, with `raw`, for the XOR and every word). (Ok case | Err (fault, case), link).
probed ops timeoutMs raw words image entry0 t0 = case R.uploadImage ops image R.maxWordsSdram False 0 timeoutMs 120 t0 of
    (Err fault, t1) -> (Err (fault, entry0), t1)
  | (Ok crc, t1) -> (
      entry1 = J.set "expected_crc" (J.JStr (R.hex8 crc)) (J.set "receive_crc_verified" (J.JBool True) entry0);
      case List.fold (fn state _ -> case state of (failure, replies, t) ->
          if failure != "" then (failure, replies, t)
          else (case asked ops "C" R.hasLineEnd timeoutMs t of
              (Err why, t2) -> (if why == "" then "serial failure" else why, replies, t2)
            | (Ok reply, t2) -> ("", trimmed reply :: replies, t2))) ("", [], t1) [1, 2, 3] of
        (failure, replies, t3) -> (
          entry2 = J.set "readbacks" (J.JArr (List.map J.JStr (L.reverse replies))) entry1;
          if failure != "" then (Err (R.Link failure, entry2), t3)
          else (entry3 = J.set "passed" (J.JBool (List.all (fn reply -> reply == R.hex8 crc) replies)) entry2;
                if raw then rawPart ops timeoutMs words image entry3 t3 else (Ok entry3, t3)))).

# Never execute these bytes: separate the receive CRC from what memory reads back. One case
# for each size and pattern; a failed case is recorded, the ROM is interrupted, and the
# next case goes on. (cases, link)
probeUploads ops timeoutMs raw order t0 = case List.fold (fn state job -> case state of (cases, t) -> (case job of (words, pattern) ->
    (entry0 = J.JObj [("words", J.JNum words), ("pattern", J.JStr pattern), ("readbacks", J.JArr []), ("receive_crc_verified", J.JBool False)];
     case (case probed ops timeoutMs raw words (patternImage pattern words) entry0 t of
         (Ok entry, t1) -> (entry, t1)
       | (Err (fault, entry), t1) -> (
           (_, t2) = ops.write (Bytes.putU8 3) t1;
           (_, t3) = ops.drain 50 500 t2;
           (J.set "error" (J.JObj [("type", J.JStr (R.kind fault)), ("message", J.JStr (R.what fault))]) (J.set "passed" (J.JBool False) entry), t3))) of
       (entry, t4) -> (
         _ = print "upload-only {words} words {pattern}: receive CRC={truth (flagOf "receive_crc_verified" entry)}, memory CRC={truth (flagOf "passed" entry)}";
         (entry :: cases, t4))))) ([], t0) (L.concatMap (fn words -> List.map (fn pattern -> (words, pattern)) order) probeSizes) of
  (cases, t5) -> (L.reverse cases, t5).

# --- guests ---
# Upload an image (the CRC check is separate from any claim about what the guest computes
# or prints), start it, and take what it sends up to DONE or the time limit.
runGuest ops image timeoutMs t = R.after (R.uploadImage ops image R.maxWordsSdram True 1 timeoutMs 120 t) (fn _ t1 ->
  R.after (R.startGuarded ops 20 t1) (fn initial t2 ->
    if R.endsWithBytes (R.ascii "DONE") initial then (Ok initial, t2)
    else R.after (R.onLink (ops.readUntil (fn b -> R.endsWithBytes (R.ascii "DONE") b) timeoutMs t2)) (fn rest t3 -> (Ok (Bytes.concat [initial, rest]), t3)))).

imageNamed name images = case L.find (fn pair -> case pair of (found, _) -> found == name) images of Some (_, bytes) -> bytes | None -> R.noBytes.
withCase entry report = J.set "cases" (J.JArr (List.concat [case J.get "cases" report of Ok cases -> (case J.items cases of Ok items -> items | Err _ -> []) | Err _ -> [], [entry]])) report.

# Each mode `repeat` times: the workload guest, then the reporter guest, which replaces the
# code but leaves the signature the workload wrote high in memory. `keep.bytes NAME BYTES`
# and `keep.report REPORT` put the evidence away as it comes. (report, Some fault when the
# link or an upload failed, link)
runGuests ops images digest timeoutMs repeat keep report0 t0 = case List.fold (fn state job -> case state of (report, fault, t) ->
    if fault != None then (report, fault, t)
    else (case job of (repetition, mode) -> (
      name = "{mode}-{repetition}";
      working = J.set "phase" (J.JStr "{name}: workload upload/run") report;
      case runGuest ops (imageNamed mode images) timeoutMs t of
          (Err failure, t1) -> (working, Some failure, t1)
        | (Ok actual, t1) -> (
            _ = keep.bytes "{name}.uart.bin" actual;
            reporting = J.set "phase" (J.JStr "{name}: signature reporter upload/run") working;
            case runGuest ops (imageNamed "reporter" images) timeoutMs t1 of
                (Err failure, t2) -> (reporting, Some failure, t2)
              | (Ok signature, t2) -> (
                  _ = keep.bytes "{name}.signature.bin" signature;
                  outputMatches = R.same actual (expectedOutput mode);
                  signatureMatches = R.same signature (expectedSignature mode digest);
                  recorded = withCase (J.JObj [("mode", J.JStr mode), ("repetition", J.JNum repetition), ("output_bytes", J.JNum (Bytes.len actual)),
                    ("output_matches", J.JBool outputMatches), ("signature_matches", J.JBool signatureMatches), ("upload_crc_verified", J.JBool True)]) reporting;
                  _ = keep.report recorded;
                  _ = print "{name}: output={truth outputMatches}, independent guest signature={truth signatureMatches}";
                  (recorded, None, t2))))))
    (report0, None, t0) (L.concatMap (fn repetition -> List.map (fn mode -> (repetition, mode)) ["silent", "burst", "paced"]) (List.range 1 repeat)) of
  (report, Some failure, t3) -> (report, Some failure, t3)
| (report, None, t3) -> (
    cases = case J.get "cases" report of Ok found -> (case J.items found of Ok items -> items | Err _ -> []) | Err _ -> [];
    (J.set "phase" (J.JStr "complete") (J.set "passed" (J.JBool (List.all (fn entry -> flagOf "output_matches" entry and flagOf "signature_matches" entry) cases)) report), None, t3)).
