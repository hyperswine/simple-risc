# Intent: build a bounded raw-readback diagnostic ROM without overwriting the board ROMs.
# The ROM is compiled into a new, isolated directory with copies of its sources; the build
# is refused when the code does not fit the original 508-word region or when the listing
# loads from the stack, and manifest.json records the command and the SHA-256 of every
# source and artifact. Run from the repository root:
#
#   sol boards/tangnano20k/bootrom/build_readback_rom.sol --out NEW_DIRECTORY [--production-control]
#
# --production-control omits the diagnostic macro, for a byte-for-byte control compilation.
C = use "../sdram/checks".
L = use "std/list".

here = "boards/tangnano20k/bootrom".
usage = "usage: build_readback_rom.sol --out NEW_DIRECTORY [--production-control]".
sources = ["bootrom.c", "crt0.S", "link.ld", "build_readback_rom.sol"].
artifacts = ["readback.bin", "readback.elf", "readback.hex", "readback.lst"].

# The directory and whether this is the production control, from the arguments in any order.
asked given = case List.fold (fn state word -> case state of (out, control, waiting, bad) ->
      if waiting then (word, control, False, bad)
      else if word == "--out" then (out, control, True, bad)
      else if String.startsWith "--out=" word then (String.slice word 6 (String.len word), control, False, bad)
      else if word == "--production-control" then (out, True, False, bad)
      else (out, control, False, True)) ("", False, False, False) given of
  (out, control, waiting, bad) -> if bad or waiting or out == "" then error usage else (out, control).

fileDigest path = Hex.encode (Sha256.bytes (unwrap (readBytes path))).

# The bytes of one little-endian word, given as eight hex digits, as the number reads.
wordOf hex at = String.join "" (List.map (fn k -> String.slice hex (at + 2 * k) (at + 2 * k + 2)) [3, 2, 1, 0]).

>! (given, control) = asked (args Unit);
   _ = case C.run ["test", "-e", given] 0 of (status, _, _) -> C.need (status != 0) "{given} exists: the ROM is built in a new directory";
   _ = C.folder given;
   out = String.trim (C.must ["sh", "-c", "cd \"$1\" && pwd -P", "sh", given] 0);
   _ = List.map (fn name -> C.must ["cp", "-p", "{here}/{name}", "{out}/{name}"] 0) sources;
   elf = "{out}/readback.elf";
   command = List.concat [["riscv64-unknown-elf-gcc", "-DROM_SDRAM"],
     if control then [] else ["-DROM_DIAGNOSTIC_READBACK"],
     ["-march=rv32i_zicsr", "-mabi=ilp32", "-Os", "-Wall", "-Wextra", "-ffreestanding", "-fno-builtin",
      "-nostdlib", "-nostartfiles", "-msmall-data-limit=0", "-fno-pic", "-fno-jump-tables",
      "-ffunction-sections", "-Wl,--gc-sections", "-Wl,--no-warn-rwx-segments", "-T", "{out}/link.ld",
      "{out}/crt0.S", "{out}/bootrom.c", "-o", elf]];
   _ = C.must command 60000;
   _ = C.must ["riscv64-unknown-elf-objcopy", "-O", "binary", elf, "{out}/readback.bin"] 0;
   raw = Hex.encode (unwrap (readBytes "{out}/readback.bin"));
   # The image is padded to whole words, then to the 2032 bytes of the code region.
   image = raw + String.repeat ((0 - String.len raw / 2) % 4) "00";
   size = String.len image / 2;
   _ = C.need (size <= 2032) "diagnostic ROM does not fit the original 508-word code region";
   code = image + String.repeat (2032 - size) "00";
   identity = Hex.encode (Sha256.bytes (Bytes.concat [unwrap (Hex.decode code), unwrap (Utf8.encode ":diagnostic-readback")]));
   # 508 code words, the two length words, and the first eight bytes of the identity.
   words = List.concat [List.map (fn i -> wordOf code (8 * i)) (List.range 0 507),
     ["00000030", "00000030", String.slice identity 0 8, String.slice identity 8 16]];
   _ = writeNow "{out}/readback.hex" (String.join "" (List.map (fn word -> "{word}\n") words));
   listing = C.must ["riscv64-unknown-elf-objdump", "-d", elf] 0;
   _ = writeNow "{out}/readback.lst" listing;
   # A load relative to sp means the ROM reads its stack, which the diagnostic must not do.
   stackLoad = case Proc.runNow (ProcessSpec ["grep", "-Eq", "(^|[^[:alnum:]_])l[wbu][[:alnum:]_]*[[:space:]]+[[:alnum:]_]+,[[:space:]]*-?[0-9]+\\(sp\\)"] "" [] listing 0) of
       Ok (ProcessResult status _ _) -> status == 0
     | Err why -> error why;
   _ = C.need (not stackLoad) "diagnostic ROM contains stack loads";
   hashes = (fn names -> C.object 1 (List.map (fn name -> (name, C.text (fileDigest "{out}/{name}"))) names));
   _ = writeNow "{out}/manifest.json" (C.object 0 [
     ("ready", C.truth True), ("diagnostic", C.truth (not control)), ("code_bytes", C.number size),
     ("command", C.array 1 (List.map C.text command)),
     ("sources", hashes sources), ("artifacts", hashes artifacts)] + "\n");
   print "Built {size} code bytes; diagnostic={if control then "False" else "True"}: {out}/readback.hex".
