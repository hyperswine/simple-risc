# Intent: record a fresh preset build; an incomplete build never becomes loadable. build.sh
# runs this from the repository root, before and after a build with SDRAM_PRESET set:
#
#   sol boards/tangnano20k/sdram/preset_manifest.sol begin DIRECTORY
#   sol boards/tangnano20k/sdram/preset_manifest.sol finish DIRECTORY RTL
#
# `begin` writes DIRECTORY/build-manifest.json as not ready, with the configuration, the ROM
# identity, the hash of every input, the revision and the tool versions. `finish` repeats
# the timing gate, hashes the artifacts and marks the manifest ready (presets.sol).
# The preset is SDRAM_PRESET (fprisc-48 when unset, for the older callers).
# Exit status: 0; 1 for a refusal, with the reason on standard error; 2 for a wrong command line.
P = use "presets".
C = use "checks".
J = use "std/jsondoc".

usage = "usage: preset_manifest.sol begin DIRECTORY | finish DIRECTORY RTL".
fail status why = _ = IO.stderrText "{why}\n"; status.

# The gate's own lines are shown, as when the build runs it.
gate argv = case C.run argv 0 of (status, out, err) -> _ = IO.stdoutText out; _ = IO.stderrText err; status.

# SHA-256 of `git diff HEAD`, through a file: a diff can hold bytes that are not text.
diffHash directory = List.fold (fn first word -> if first == "" then word else first) ""
  (String.words (C.must ["sh", "-c", "set -e; git diff HEAD > \"$1\"; if command -v sha256sum > /dev/null; then sha256sum < \"$1\"; else shasum -a 256 < \"$1\"; fi; rm -f \"$1\"", "sh", "{directory}/.source-diff"] 0)).

begin name config manifest directory =
  # Even missing tools or unreadable source inputs must invalidate an earlier success
  # before the new build's provenance is collected.
  _ = writeNow manifest "\{\"preset\": {C.text name}, \"ready\": false}\n";
  case P.inputs Unit of
      Err why -> fail 1 why
    | Ok hashed -> (
        hashes = P.byName hashed;
        report = J.JObj [
          ("preset", J.JStr name), ("configuration", config), ("rom_identity", P.romIdentity hashes config), ("ready", J.JBool False),
          ("qualification", J.JStr "internal STA only; SDRAM I/O/PVT unqualified"),
          ("source_root", J.JStr (String.trim (C.must ["pwd", "-P"] 0))),
          ("inputs", J.JObj (List.map (fn pair -> case pair of (path, hash) -> (path, J.JStr hash)) hashes)),
          ("revision", J.JStr (String.trim (C.must ["git", "rev-parse", "HEAD"] 0))),
          ("source_diff_sha256", J.JStr (diffHash directory)),
          ("tools", J.JObj [("ghc", J.JStr (String.trim (C.must ["ghc-9.8.2", "--numeric-version"] 0))),
                            ("cabal", J.JStr (String.trim (C.must ["cabal", "--numeric-version"] 0)))])];
        _ = writeNow manifest (C.pyJson 0 report + "\n");
        0).

go action directory rest =
  name = P.chosen (Sys.env "SDRAM_PRESET");
  case P.configOf name of
      Err why -> fail 1 why
    | Ok config -> (
        # By its full name: a broken PATH must still reach the line that invalidates.
        _ = C.must ["/bin/mkdir", "-p", directory] 0;
        if action == "begin" then begin name config "{directory}/build-manifest.json" directory
        else if action == "finish" then (case rest of
            rtl :: _ -> (case P.finishIn (C.resolved directory) name rtl P.inputs gate of Ok _ -> 0 | Err why -> fail 1 why)
          | [] -> fail 2 usage)
        else fail 1 "expected begin or finish").

>! Script.exit (case args Unit of action :: directory :: rest -> go action directory rest | _ -> fail 2 usage).
