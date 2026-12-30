# Intent: exercise both actual ROM C parsers with native UART and memory hooks. It catches
# a loader that mishandles a large upload or a bound, quickly and with no simulator.
# RTL/UART execution is a separate check: sdram/check_pipeline_rtl.py --boot-loader
# --loader-command H. Run from the repository root:
#
#   sol boards/tangnano20k/bootrom/check_loader.sol
#
# It builds the three variants under output/tangnano20k/bootrom/host-test, runs each and
# keeps what it printed in <variant>.log.
C = use "../sdram/checks".

here = "boards/tangnano20k/bootrom".
out = "output/tangnano20k/bootrom/host-test".

defines variant = List.concat [
  if String.startsWith "sdram" variant then ["-DROM_SDRAM"] else [],
  if variant == "sdram-diagnostic" then ["-DROM_DIAGNOSTIC_READBACK"] else []].

>! _ = C.folder out;
   _ = List.map (fn variant -> (
       image = "{out}/{variant}";
       _ = C.must (List.concat [["cc", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-DROM_HOST_TEST"],
         defines variant, ["{here}/bootrom.c", "{here}/test_host.c", "-o", image]]) 0;
       printed = C.must [image] 0;
       _ = writeNow "{out}/{variant}.log" printed;
       C.echo printed)) ["bram", "sdram", "sdram-diagnostic"];
   Unit.
