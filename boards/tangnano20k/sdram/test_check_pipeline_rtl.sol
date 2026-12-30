# Intent: exercise what the pipeline RTL check and the reset check decide without a
# simulator (pipeline_rtl.sol): which command lines are refused and why, the name of the
# usual output folder, the guest's multiplication constants, the image file and the line a
# passing run must print. Run from the repository root:
#
#   sol boards/tangnano20k/sdram/test_check_pipeline_rtl.sol
#
# What each test catches is in its name. The folder names and constants are the ones
# check_pipeline_rtl.py gave; the simulations themselves run in CI through
# check_pipeline_rtl.sol.
R = use "pipeline_rtl".
Test = use "std/test".
Str = use "std/string".

same name found wanted = Test.equal name wanted found.
refusal words = R.check (R.parsed (Str.split " " words)).
folder words = R.folderName (R.parsed (if words == "" then [] else Str.split " " words)) "" "".
upload = "--boot-loader --loader-command U --uart-bit-cycles 32".

>! guest = readPath "boards/tangnano20k/sdram/pipeline_guest.S";
   loader = readPath "boards/tangnano20k/sdram/pipeline_loader_guest.S";
   Script.exit (Test.run [
     same "command line: the five lines CI runs are accepted" (List.map refusal [
         "--generated g --cache-ways 2 --cache-line-bits 7 --simulator verilator",
         "--generated g {upload} --cache-ways 1 --cache-line-bits 12 --simulator verilator",
         "--generated g {upload} --upload-pattern zero --upload-words 16 --cache-ways 2 --cache-line-bits 7 --simulator verilator",
         "--generated g {upload} --upload-pattern sequence --upload-words 16 --raw-readback --rom-file r.hex --cache-ways 2 --cache-line-bits 7 --simulator verilator",
         "--generated g --compressed --cache-ways 2 --cache-line-bits 7 --simulator verilator"]) ["", "", "", "", ""],
     same "command line: a UART bit time that is odd, too short or too long is refused" (List.map refusal ["--uart-bit-cycles 33", "--uart-bit-cycles 30", "--uart-bit-cycles 1026", "--uart-bit-cycles 1024 --boot-loader"])
       ["--uart-bit-cycles must be even and between 32 and 1024", "--uart-bit-cycles must be even and between 32 and 1024", "--uart-bit-cycles must be even and between 32 and 1024", ""],
     same "command line: the pin model and a loader command need the boot loader" (List.map refusal ["--pin-model", "--loader-command U", "--loader-command R"])
       ["--pin-model currently requires --boot-loader", "--loader-command requires --boot-loader", ""],
     same "command line: pin timing outside its range is refused, and at its edges accepted" (List.map (fn words -> refusal "--boot-loader --pin-model {words}")
         ["--pin-freq-mhz 0", "--pin-freq-mhz 101", "--pin-freq-mhz 100", "--pin-phase-degrees 0.5", "--pin-phase-degrees 359.5", "--pin-phase-degrees nan", "--pin-phase-degrees 359",
          "--pin-tac-ns -0.1", "--pin-tac-ns 20.9", "--pin-freq-mhz 100 --pin-tac-ns 10", "--pin-freq-mhz 100 --pin-tac-ns 9.9"])
       ["--pin-freq-mhz must be between 1 and 100", "--pin-freq-mhz must be between 1 and 100", "", "--pin-phase-degrees must be between 1 and 359", "--pin-phase-degrees must be between 1 and 359",
        "--pin-phase-degrees must be between 1 and 359", "", "--pin-tac-ns must be finite, nonnegative and less than one clock", "--pin-tac-ns must be finite, nonnegative and less than one clock",
        "--pin-tac-ns must be finite, nonnegative and less than one clock", ""],
     same "command line: pin timing without the pin model would be ignored, so it is refused" (List.map refusal ["--pin-tac-ns 1", "--pin-freq-mhz 54", "--pin-phase-degrees 90", "--pin-phase-degrees 180"])
       ["pin timing overrides require --pin-model", "pin timing overrides require --pin-model", "pin timing overrides require --pin-model", ""],
     same "command line: an upload pattern needs the framed loader, a word count in range, and for raw readback a ROM" (List.map refusal
         ["--boot-loader --upload-pattern zero", "--boot-loader --loader-command H --upload-pattern zero", "{upload} --upload-pattern zero --upload-words 0", "{upload} --upload-pattern zero --upload-words 16385", "{upload} --upload-pattern ones --upload-words 16384",
          "{upload} --upload-pattern zero --raw-readback", "{upload} --raw-readback --rom-file r.hex"])
       ["--upload-pattern requires --boot-loader --loader-command U", "--upload-pattern requires --boot-loader --loader-command U", "--upload-words must be 1..16384", "--upload-words must be 1..16384", "",
        "--raw-readback requires --upload-pattern and --rom-file", "--raw-readback requires --upload-pattern and --rom-file"],
     same "command line: a value outside its choices, a number that is not one, an unknown word and a missing value are named" (List.map refusal
         ["--simulator vcs", "--cache-ways 3", "--cache-line-bits 6", "--timeout x", "--timeout 0", "--bogus", "--out", "--out --compressed", "--pin-tac-ns x --boot-loader --pin-model"])
       ["argument --simulator: invalid choice: 'vcs' (choose from iverilog, verilator)", "argument --cache-ways: invalid choice: '3' (choose from 1, 2)",
        "argument --cache-line-bits: invalid choice: '6' (choose from 7, 8, 9, 10, 11, 12)", "argument --timeout: invalid int value: 'x'", "--timeout must be a positive number of seconds",
        "unrecognized arguments: --bogus", "argument --out: expected one argument", "argument --out: expected one argument", "argument --pin-tac-ns: invalid float value: 'x'"],
     same "command line: NAME=VALUE is read as NAME VALUE" (R.valueOf "--out" (R.parsed ["--out=a/b", "--cache-ways=1"]) "", R.valueOf "--cache-ways" (R.parsed ["--out=a/b", "--cache-ways=1"]) "2") ("a/b", "1"),

     same "output folder: each thing that changes the simulation is in the name" (List.map folder ["", "--compressed --cdc-bridge", "--boot-loader --loader-command D", "--boot-loader --loader-command H --uart-bit-cycles 64",
         "{upload} --upload-pattern sequence --upload-words 16 --raw-readback --rom-file r.hex --cache-ways 2 --cache-line-bits 7 --simulator verilator", "{upload} --cache-ways 1 --cache-line-bits 12 --simulator verilator"])
       ["output/tangnano20k/pipeline-rtl-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-c-cdc-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-loader-dump-w2-l11-iverilog",
        "output/tangnano20k/pipeline-rtl-loader-uart64-extended-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-loader-uart32-framed-upload-sequence-16-raw-w2-l7-verilator",
        "output/tangnano20k/pipeline-rtl-loader-uart32-framed-w1-l12-verilator"],
     same "output folder: unusual pin timing is named, a float as Python wrote it; the usual timing is not" (List.map (fn words -> folder "--boot-loader --pin-model{words}")
         ["", " --pin-freq-mhz 54 --pin-phase-degrees 135 --pin-tac-ns 5.4", " --pin-freq-mhz 54", " --pin-phase-degrees 112.5 --pin-tac-ns 2.5", " --pin-phase-degrees 180 --pin-tac-ns 0"])
       ["output/tangnano20k/pipeline-rtl-loader-pins-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-loader-pins-f54-p135.0-t5.4-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-loader-pins-f54-p180-t0-w2-l11-iverilog",
        "output/tangnano20k/pipeline-rtl-loader-pins-f48-p112.5-t2.5-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-loader-pins-w2-l11-iverilog"],
     same "output folder: replacement RTL is named by its file stem" (R.folderName (R.parsed []) "slow_burst" "", R.folderName (R.parsed ["--cdc-bridge"]) "slow_burst" "sdram_alt", R.stem "/x/y/sdram.alt.v")
       ("output/tangnano20k/pipeline-rtl-adapter-slow_burst-w2-l11-iverilog", "output/tangnano20k/pipeline-rtl-cdc-adapter-slow_burst-controller-sdram_alt-w2-l11-iverilog", "sdram.alt"),
     same "testbench parameters: a usual phase is 180, a given one a float; the delay is always a float" (List.map (fn words -> (R.phaseText (R.parsed words), R.tacText (R.parsed words)))
         [[], ["--pin-phase-degrees", "180"], ["--pin-phase-degrees", "112.5", "--pin-tac-ns", "5"]]) [("180", "0.0"), ("180.0", "0.0"), ("112.5", "5.0")],
     same "receipt: a path is recorded as given, without a final or doubled slash" (List.map R.tidy ["a/b/", "./a//b", "/a/b", "a"]) ["a/b", "a/b", "/a/b", "a"],

     same "guest: the three products of -123456789 * 12345 are the ones MUL, MULH and MULHU give" (R.mulLow, R.mulHigh, R.mulUnsignedHigh) ("0x261b6653", "-355", "11990"),
     same "guest: each product is written in place of its own name" (R.withProducts "li t1,MUL_LOW\nli t1,MUL_HIGH\nli t1,MUL_UNSIGNED_HIGH\n") "li t1,0x261b6653\nli t1,-355\nli t1,11990\n",
     same "guest: the program asks for each product once and none is left as a name" (List.map (fn name -> Str.count name guest) ["li t1,MUL_LOW", "li t1,MUL_HIGH", "li t1,MUL_UNSIGNED_HIGH"], String.contains "MUL_" (R.withProducts guest)) ([1, 1, 1], False),
     same "guest: the labels the effect monitor is given are in the program" (List.map (fn label -> Str.count "\n{label}:\n" guest) ["effect_once", "effect_padding", "effect_skip"]) [1, 1, 1],
     Test.that "guest: the loader guest is a program of its own with an entry point" (String.contains "_start" loader and not (String.contains "effect_once" loader)),
     same "numbers: hex as Python's hex() and nm write it" (List.map R.plainHex [0, 15, 639329875, 4294967295], R.hexValue "80000010", R.hex8 19, List.map R.isHex ["80000abc", "8000g000"])
       (["0", "f", "261b6653", "ffffffff"], 2147483664, "00000013", [True, False]),

     same "image: the sequence pattern is (73 i + 19) mod 256, zero and ones are constant" (R.patternBytes "sequence" 2, R.patternBytes "zero" 1, R.patternBytes "ones" 1) ([19, 92, 165, 238, 55, 128, 201, 18], [0, 0, 0, 0], [255, 255, 255, 255]),
     same "image: words are written little-endian, one a line, with a final line end" (R.imageHex (R.patternBytes "sequence" 2), R.imageHex [1, 0, 0, 128]) ("eea55c13\n12c98037\n", "80000001\n"),
     same "image: a guest is padded with zeros to whole words, and a whole one is left alone" (R.padded [1, 2, 3, 4, 5], R.padded [1, 2, 3, 4], R.padded []) ([1, 2, 3, 4, 5, 0, 0, 0], [1, 2, 3, 4], []),
     same "verdict: each loader mode has its own passing line, so one mode cannot pass for another" (List.map (fn mode -> case mode of (boot, command, pattern) -> R.expectedLine boot command pattern)
         [(False, "R", ""), (True, "R", ""), (True, "U", ""), (True, "U", "zero"), (True, "D", ""), (True, "H", "")])
       ["PASS: pipeline/cache guest", "PASS: actual ROM UART loader", "PASS: ROM I/U/C/G framed upload", "PASS: ROM I/U/C upload-only", "PASS: debug ROM memory dump", "PASS: extended ROM T/Q/V/H UART loader"],

     same "reset check: a core is renamed, with identifiers reserved in SystemVerilog made safe" (R.renamedCore "baseline" "module sdram_pipeline_risc\n  ( input wire new\n  );\nendmodule\n")
       (Ok "module baseline_core\n  ( input wire new_sv\n  );\nendmodule\n"),
     same "reset check: a file without the core, or with two, is refused by name" (R.renamedCore "candidate" "module other\nendmodule\n", R.renamedCore "candidate" "module sdram_pipeline_risc\nendmodule\nmodule sdram_pipeline_risc\nendmodule\n")
       (Err "candidate: expected exactly one \"module sdram_pipeline_risc\", found 0", Err "candidate: expected exactly one \"module sdram_pipeline_risc\", found 2")]).
