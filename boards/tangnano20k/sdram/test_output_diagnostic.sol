# Intent: check the output diagnostic (diagnostic.sol) against things it does not share
# code with: the real C workload and reporter compiled for the host, the linker script's
# startup symbols, and a scripted ROM standing in for a board. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/test_output_diagnostic.sol
#
# What each test catches is in its name. The host-oracle group needs a native C compiler
# (cc) and the startup group riscv64-unknown-elf-gcc; a group whose tool is missing is
# named as skipped on standard output and is not counted as passed.
unsafe program.
D = use "diagnostic".
R = use "../rom_protocol".
C = use "checks".
J = use "std/jsondoc".
L = use "std/list".
Str = use "std/string".
Test = use "std/test".

here = "boards/tangnano20k/sdram".
scratch = "output/tangnano20k/output-diagnostic-tests".
same name found wanted = Test.equal name wanted found.
refusal result = case result of Ok _ -> "accepted" | Err why -> why.
has tool = case C.run ["sh", "-c", "command -v \"$1\"", "sh", tool] 0 of (0, _, _) -> True | _ -> False.
within path doc = case J.path path doc of Ok value -> J.render value | Err _ -> "absent".

harness = "#include <stdint.h>\n#include <stdio.h>\nvolatile uint32_t diagnostic_signature[6], diagnostic_data[32768];\nvoid diagnostic_put(uint32_t c) \{ putchar(c); }\nint guest_main(void), reporter_main(void);\nint main(void) \{\n  if (guest_main()) return 1;\n  fputs(\"DONE\", stdout);\n  if (reporter_main()) return 2;\n  fputs(\"DONE\", stdout);\n  return 0;\n}\n".

# --- a scripted ROM ---
# It keeps what is uploaded and answers I, U, C, V, D and G as the boot ROM does. `fault`
# makes it misbehave in one way; `guests` counts the programs started (workload, reporter,
# workload, ... in the order the diagnostic runs them) and `loaded` keeps the first
# character of each image it accepted.
rom fault = { fault = fault, rx = R.noBytes, heard = [], image = R.noBytes, checks = 0, guests = 0, interrupts = 0, loaded = "" }.
queue bytes f = { f | rx = Bytes.concat [f.rx, bytes] }.
payloadOf frame = case Bytes.slice 13 (Bytes.len frame - 17) frame of Ok payload -> payload | Err _ -> R.noBytes.
words f = Bytes.len f.image / 4.
wordsOf f = List.map (fn i -> D.wordAt i f.image) (D.upTo (words f)).
answer bytes f =
  if R.same bytes (Bytes.putU8 3) then { f | interrupts = f.interrupts + 1 }
  else if R.same bytes (R.ascii "I") then queue (R.ascii "SRID1 isa=rv32imc cpu=00000030 mem=00000030 ram=00800000 max=00200000 cap=PMXQVHTUICGD id=0123456789abcdef\n") f
  else if R.startsWithBytes (R.ascii "U") bytes then (
    payload = payloadOf bytes;
    if f.fault == "reject 128" and Bytes.len payload == 512 then queue (R.ascii "ERR TMO\n") f
    else if f.fault == "reject all" then queue (R.ascii "ERR CRC\n") f
    else queue (R.ascii "OK {R.hex8 (Bytes.crc32 payload)}\n") { f | image = payload, loaded = f.loaded + D.shown (unwrap (Bytes.slice 0 1 payload)) })
  else if R.same bytes (R.ascii "C") then (
    crc = Bytes.crc32 f.image;
    queue (R.ascii "{R.hex8 (if f.fault == "memory 16" and words f == 16 and f.checks % 3 == 1 then bxor crc 16 else crc)}\n") { f | checks = f.checks + 1 })
  else if R.same bytes (R.ascii "V") then queue (R.ascii "{R.hex8 (List.fold bxor 0 (wordsOf f))}\r\n") f
  else if R.same bytes (R.ascii "D") then queue (R.ascii (String.join "\n" (List.concat [[R.hex8 (words f)],
      List.map (fn pair -> case pair of (i, word) -> R.hex8 (if f.fault == "word 5 of 16" and words f == 16 and i == 5 then bxor word 8388608 else word)) (L.indexed (wordsOf f)),
      [if f.fault == "no footer" then "ENDED" else "END"]]) + "\n")) f
  else if R.same bytes (R.ascii "G") then (
    workload = case L.get ((f.guests % 6) / 2) ["silent", "burst", "paced"] of Some mode -> mode | None -> "";
    reporter = f.guests % 2 == 1;
    sent = if reporter then (if f.fault == "short signature" and workload == "burst" then R.ascii "SIGNATURE 5354" else D.expectedSignature workload (D.reference Unit))
           else if f.fault == "paced byte" and workload == "paced" then Bytes.concat [R.ascii "~", unwrap (Bytes.slice 1 4099 (D.expectedOutput workload))]
           else D.expectedOutput workload;
    queue sent { f | guests = f.guests + 1 })
  else f.
romOps = {
  write = fn bytes f -> (Ok Unit, answer bytes { f | heard = Bytes.slice 0 1 bytes :: f.heard }),
  readUntil = fn done ms f -> (Ok f.rx, { f | rx = R.noBytes }),
  drain = fn quietMs maxMs f -> (Ok f.rx, { f | rx = R.noBytes }),
  canSetBaud = False,
  setBaud = fn baud f -> (Err "fixed", f) }.
commands f = String.join "" (List.map (fn first -> case first of Ok byte -> (if R.same byte (Bytes.putU8 3) then "^" else D.shown byte) | Err _ -> "?") (L.reverse f.heard)).

probes fault raw = D.probeUploads romOps 1000 raw D.patterns (rom fault).
failing cases = List.map (fn entry -> "{within ["words"] entry} {D.textOf "pattern" entry}") (List.filter (fn entry -> not (D.flagOf "passed" entry)) cases).
nothing = { bytes = fn name bytes -> Unit, report = fn latest -> Unit }.
images = [("silent", R.ascii "s..."), ("burst", R.ascii "b..."), ("paced", R.ascii "p..."), ("reporter", R.ascii "r...")].
guests fault repeat = D.runGuests romOps images (D.reference Unit) 1000 repeat nothing (J.JObj [("passed", J.JBool False), ("cases", J.JArr [])]) (rom fault).
cases report = case J.get "cases" report of Ok found -> (case J.items found of Ok items -> items | Err _ -> []) | Err _ -> [].

# --- the host oracle: the real workload and reporter, compiled for this machine ---
hostTests _ =
  common = ["cc", "-O2", "-std=c11", "-DDIAGNOSTIC_HOST_TEST"];
  _ = C.must (List.concat [common, ["-DREPORT_SIGNATURE", "-Dmain=reporter_main", "-c", "{here}/output_diagnostic.c", "-o", "{scratch}/reporter.o"]]) 0;
  digest = D.reference Unit;
  List.map (fn mode -> case mode of (name, number) -> (
    _ = C.must (List.concat [common, ["-DOUTPUT_MODE={number}", "-Dmain=guest_main", "-c", "{here}/output_diagnostic.c", "-o", "{scratch}/guest.o"]]) 0;
    _ = C.must ["cc", "{scratch}/harness.c", "{scratch}/guest.o", "{scratch}/reporter.o", "-o", "{scratch}/diagnostic"] 0;
    same "host oracle: the {name} workload prints, and leaves in memory, what the diagnostic expects"
      (case C.run ["{scratch}/diagnostic"] 5000 of (code, out, _) -> (code, Hex.encode (unwrap (Utf8.encode out))))
      (0, Hex.encode (Bytes.concat [D.expectedOutput name, D.expectedSignature name digest])))) [("silent", 0), ("burst", 1), ("paced", 2)].

# --- startup: a one-byte .rodata and no .bss input must not leave the BSS loop unaligned ---
# With no BSS input section, the old script defined _bss_start immediately after the one
# byte of rodata and the startup sw trapped.
startupTests _ =
  _ = writeNow "{scratch}/odd.S" ".section .text.entry,\"ax\"\n.globl _start\n_start: nop\n.section .rodata\n.byte 1\n";
  _ = C.must ["riscv64-unknown-elf-gcc", "-march=rv32im", "-mabi=ilp32", "-nostdlib", "-T", "{here}/link.ld", "{scratch}/odd.S", "-o", "{scratch}/odd.elf"] 0;
  bounds = L.concatMap (fn line -> case String.words line of [address, _, name] -> (if name == "_bss_start" or name == "_bss_end" then [(name, R.hexValue address)] else []) | _ -> [])
    (String.lines (C.must ["riscv64-unknown-elf-nm", "{scratch}/odd.elf"] 0));
  place = fn wanted -> case L.find (fn pair -> case pair of (name, _) -> name == wanted) bounds of Some (_, address) -> address | None -> 0 - 1;
  [same "startup: both BSS bounds are defined once" (List.len bounds, place "_bss_start" >= 0, place "_bss_end" >= 0) (2, True, True),
   same "startup: the BSS bounds are word-aligned and, with no BSS, equal" (place "_bss_start" % 4, place "_bss_end" % 4, place "_bss_start" == place "_bss_end") (0, 0, True)].

>! _ = C.must ["rm", "-rf", scratch] 0;
   _ = C.folder scratch;
   _ = writeNow "{scratch}/harness.c" harness;
   digest = D.reference Unit;
   good = "00000002\n11223344\n89abcdef\nEND\n";
   host = if has "cc" then hostTests Unit else (_ = print "skipped: host oracle (no cc)"; []);
   startup = if has "riscv64-unknown-elf-gcc" then startupTests Unit else (_ = print "skipped: startup alignment (no riscv64-unknown-elf-gcc)"; []);
   status = Test.run (List.concat [[
     same "raw readback: count, words and footer give the bytes, least significant first" (case D.parseRawReadback (R.ascii good) 2 of Ok bytes -> Hex.encode bytes | Err why -> why) "44332211efcdab89",
     same "raw readback: a count line that is not the expected count is refused" (refusal (D.parseRawReadback (R.ascii "00000001\n11223344\nEND\n") 2)) "raw readback count/footer mismatch",
     same "raw readback: a count line for another number of words is refused, though the lines add up" (refusal (D.parseRawReadback (R.ascii "00000003\n11223344\n89abcdef\nEND\n") 2)) "raw readback count/footer mismatch",
     same "raw readback: a missing word is refused" (refusal (D.parseRawReadback (R.ascii "00000002\n11223344\nEND\n") 2)) "raw readback count/footer mismatch",
     same "raw readback: a word that is not eight lowercase hex digits is refused" (refusal (D.parseRawReadback (R.ascii "00000002\n11223344\n89abcdeg\nEND\n") 2)) "raw readback word is not eight lowercase hex digits",
     same "raw readback: an upper-case or padded word is refused" (refusal (D.parseRawReadback (R.ascii "00000002\n11223344\n89ABCDEF\nEND\n") 2), refusal (D.parseRawReadback (R.ascii "00000002\n11223344\n 89abcdef\nEND\n") 2))
       ("raw readback word is not eight lowercase hex digits", "raw readback word is not eight lowercase hex digits"),
     same "raw readback: a missing footer is refused" (refusal (D.parseRawReadback (R.ascii "00000002\n11223344\n89abcdef\n") 2)) "raw readback count/footer mismatch",
     same "raw readback: lines may end in \\r\\n" (case D.parseRawReadback (R.ascii "00000001\r\n00000010\r\nEND\r\n") 1 of Ok bytes -> Hex.encode bytes | Err why -> why) "10000000",

     same "oracle: the reference digest is the one diagnose_output.py computed" digest 2311643899,
     same "oracle: silent prints only DONE; the others 4096 bytes before it" (Hex.encode (D.expectedOutput "silent"), Bytes.len (D.expectedOutput "burst"), Bytes.len (D.expectedOutput "paced")) ("444f4e45", 4100, 4100),
     same "oracle: the burst output is the one diagnose_output.py expected" (Hex.encode (Sha256.bytes (D.expectedOutput "burst"))) "595fdb1908ce8162388c2d2e946f0e1de38cb00d675dd29857168f767bdeb7be",
     same "oracle: the signature lines are the ones diagnose_output.py expected"
       (Hex.encode (Sha256.bytes (D.expectedSignature "silent" digest)), Hex.encode (Sha256.bytes (D.expectedSignature "paced" digest)))
       ("f6781eefe677f7cc2d3ec64648ec4f3548d72ba73f52f46db037e95b744591e1", "96e988cf287409ab23a14c68ec2b87952bfe417953f614e47cb891906d49c55f"),
     same "oracle: the three probe patterns" (Hex.encode (D.patternImage "zero" 1), Hex.encode (D.patternImage "ones" 1), Hex.encode (D.patternImage "sequence" 2)) ("00000000", "ffffffff", "135ca5ee3780c912"),
     same "oracle: bytes outside ASCII are shown escaped, and a reply is shown without its line end" (D.shown (unwrap (Hex.decode "41ff0a")), D.trimmed (R.ascii " 0000abcd\r\n")) ("A\\xff\n", "0000abcd"),

     same "probes: a sound ROM passes all twelve, and no program is ever started"
       (case probes "" False of (cases, f) -> (List.len cases, failing cases, f.guests, String.contains "G" (commands f), String.slice (commands f) 0 8)) (12, [], 0, False, "UCCCUCCC"),
     same "probes: each case records the receive CRC and three equal readbacks"
       (case probes "" False of (first :: _, _) -> (within ["receive_crc_verified"] first, within ["readbacks"] first, within ["expected_crc"] first) | _ -> ("", "", ""))
       ("true", "[\"2144df1c\",\"2144df1c\",\"2144df1c\"]", "\"2144df1c\""),
     same "probes: the patterns are tried in the order given" (case D.probeUploads romOps 1000 False ["sequence", "zero", "ones"] (rom "") of (cases, _) -> List.map (fn entry -> D.textOf "pattern" entry) (List.take 3 cases)) ["sequence", "zero", "ones"],
     same "probes: one differing memory CRC fails its cases though the upload was acknowledged"
       (case probes "memory 16" False of (cases, _) -> (failing cases, List.all (fn entry -> D.flagOf "receive_crc_verified" entry) cases)) (["16 zero", "16 ones", "16 sequence"], True),
     same "probes: a refused upload is recorded with its reason, the ROM is interrupted, and the later cases still run"
       (case probes "reject 128" False of (cases, f) -> (failing cases, f.interrupts, List.len cases,
          L.concatMap (fn entry -> if within ["words"] entry == "128" then [within ["error"] entry, within ["receive_crc_verified"] entry, within ["readbacks"] entry] else []) (List.take 7 cases)))
       (["128 zero", "128 ones", "128 sequence"], 3, 12, ["\{\"type\":\"UploadError\",\"message\":\"ROM rejected upload with ERR TMO\"}", "false", "[]"]),
     same "raw probes: XOR and every word are asked for and agree" (case probes "" True of (cases, f) -> (failing cases, String.slice (commands f) 0 6,
          case cases of first :: _ -> (within ["xor_readback"] first, within ["expected_xor"] first, within ["raw_matches"] first, within ["raw_word_mismatches"] first, within ["host_crc_of_raw"] first) | [] -> ("", "", "", "", "")))
       ([], "UCCCVD", ("\"00000000\"", "\"00000000\"", "true", "[]", "\"2144df1c\"")),
     same "raw probes: a word that differs in memory is named, though the CRC agreed"
       (case probes "word 5 of 16" True of (cases, _) -> (failing cases, L.concatMap (fn entry -> if within ["words"] entry == "16" and D.textOf "pattern" entry == "zero" then [within ["raw_word_mismatches"] entry, within ["raw_matches"] entry] else []) cases))
       (["16 zero", "16 ones", "16 sequence"], ["[\{\"index\":5,\"expected\":\"00000000\",\"actual\":\"00008000\"}]", "false"]),
     same "raw probes: a reply without its footer is an error of the case, with the reply kept"
       (case probes "no footer" True of (cases, f) -> (List.len (failing cases), f.interrupts, case cases of first :: _ -> (within ["error", "message"] first, D.textOf "raw_reply" first) | [] -> ("", "")))
       (12, 12, ("\"raw readback count/footer mismatch\"", "00000001\n00000000\nENDED\n")),

     same "guests: a sound board passes every mode of every repetition" (case guests "" 2 of (report, fault, f) ->
         (within ["passed"] report, within ["phase"] report, fault == None, List.len (cases report), f.guests, List.map (fn entry -> "{D.textOf "mode" entry}-{within ["repetition"] entry}") (cases report)))
       ("true", "\"complete\"", True, 6, 12, ["silent-1", "burst-1", "paced-1", "silent-2", "burst-2", "paced-2"]),
     same "guests: each workload is followed by the reporter image, and every upload is read back before it is started"
       (case guests "" 1 of (_, _, f) -> (f.loaded, commands f)) ("srbrpr", "UCGUCGUCGUCGUCGUCG"),
     same "guests: one case records output size, both comparisons and the verified upload" (case guests "" 1 of (report, _, _) -> List.map J.render (List.take 1 (List.drop 1 (cases report))))
       ["\{\"mode\":\"burst\",\"repetition\":1,\"output_bytes\":4100,\"output_matches\":true,\"signature_matches\":true,\"upload_crc_verified\":true}"],
     same "guests: one wrong output byte among the right number fails that mode's output only" (case guests "paced byte" 1 of (report, _, _) ->
         (within ["passed"] report, List.map (fn entry -> (D.flagOf "output_matches" entry, D.flagOf "signature_matches" entry)) (cases report)))
       ("false", [(True, True), (True, True), (False, True)]),
     same "guests: a signature that stops short fails that mode's signature only" (case guests "short signature" 1 of (report, _, _) ->
         (within ["passed"] report, List.map (fn entry -> (D.flagOf "output_matches" entry, D.flagOf "signature_matches" entry)) (cases report)))
       ("false", [(True, True), (True, False), (True, True)]),
     same "guests: a failed upload stops the run in its phase, with nothing claimed" (case guests "reject all" 1 of (report, fault, f) ->
         (within ["passed"] report, within ["phase"] report, case fault of Some failure -> "{R.kind failure}: {R.what failure}" | None -> "none", List.len (cases report), f.guests))
       ("false", "\"silent-1: workload upload/run\"", "UploadError: ROM rejected upload with ERR CRC", 0, 0)],
     host, startup]);
   _ = C.must ["rm", "-rf", scratch] 0;
   Script.exit status.
