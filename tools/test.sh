#!/bin/zsh
# The safe tests. Nothing here touches the installed Holler, the keyboard, the clipboard, the microphone or the
# screen, so it can run while the Mac is in use.
#   1. build, then the self-tests (key handling, transcript, spacing, media rules, updates, overlay layout, tools)
#   2. speech: a spoken test file through Apple's on-device recogniser, the same path live dictation uses
#   3. overlay pictures, drawn off-screen into build/test/ghost/
#   4. the browser-box tests check themselves headlessly (Tests/web, skipped if Node isn't installed)
# The live tests that do take over the Mac are tools/e2e.sh and `npm run live` in Tests/web.
set -u
cd "${0:A:h}/.."
OUT=$PWD/build/test; rm -rf $OUT; mkdir -p $OUT
BIN=$PWD/build/Holler.app/Contents/MacOS/Holler
pass=0; fail=0; skip=0
ok()   { print "PASS $1"; ((pass++)); return 0 }
bad()  { print "FAIL $1"; ((fail++)); return 0 }
skip() { print "SKIP $1"; ((skip++)); return 0 }

print "== build and self-tests"
if ./build.sh > $OUT/build.txt 2>&1; then ok "build"; else bad "build (see build/test/build.txt)"; tail -5 $OUT/build.txt; exit 1; fi
if $BIN --selftest > $OUT/selftest.txt 2>&1; then ok "self-tests: $(tail -1 $OUT/selftest.txt)"
else bad "self-tests"; grep FAIL $OUT/selftest.txt; fi

print "== speech"
say -o $OUT/short.aiff "Testing Holler in the garden"
say -o $OUT/long.aiff "I went out to the garden this morning and checked on the tomatoes. They are coming along nicely, but the lettuce needs more water. Then I came home and had lunch on the porch."
short=$($BIN --transcribe $OUT/short.aiff --punctuated 2>$OUT/speech-errors.txt)
if [[ $? != 0 ]]; then bad "Apple's recogniser did not answer: $(head -1 $OUT/speech-errors.txt)"
else
  [[ "${short:l}" == *"testing holler in the garden"* ]] && ok "short sentence heard" || bad "short sentence: [$short]"
  long=$($BIN --transcribe $OUT/long.aiff --punctuated 2>>$OUT/speech-errors.txt)
  [[ "${long:l}" == *"tomatoes"*"lettuce"*"porch"* ]] && ok "long passage heard start to end" || bad "long passage: [$long]"
  [[ "$long" == *"tomatoes. They"* ]] && ok "punctuation and capitals on" || bad "no sentence break: [$long]"
  plain=$($BIN --transcribe $OUT/long.aiff --plain 2>>$OUT/speech-errors.txt)
  [[ "$plain" != *"."* && "${plain:l}" == *"tomatoes they"* ]] && ok "punctuation off gives Apple's raw text" || bad "plain: [$plain]"
  # Two seconds of digital silence, written by hand so no extra tool is needed.
  if /usr/bin/python3 -c 'import sys, wave; w = wave.open(sys.argv[1], "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(bytes(64000)); w.close()' $OUT/silence.wav 2>/dev/null; then
    none=$($BIN --transcribe $OUT/silence.wav 2>>$OUT/speech-errors.txt)
    [[ $? == 0 && -z "$none" ]] && ok "silence gives no words" || bad "silence gave: [$none]"
  else skip "silence check (python3 not available)"; fi
fi

print "== overlay pictures"
if $BIN --ghost-pictures $OUT/ghost > $OUT/ghost.txt 2>&1; then
  n=$(ls $OUT/ghost/*.png 2>/dev/null | wc -l | tr -d ' ')
  small=$(find $OUT/ghost -name '*.png' -size -2k | wc -l | tr -d ' ')
  [[ $n -ge 10 && $small == 0 ]] && ok "$n overlay pictures drawn (build/test/ghost/)" || bad "overlay pictures: $n drawn, $small empty"
else bad "overlay pictures"; cat $OUT/ghost.txt; fi

print "== browser-box harness (headless self-check)"
if command -v npm >/dev/null 2>&1; then
  ( cd Tests/web && { [[ -d node_modules ]] || npm install --no-audit --no-fund >/dev/null 2>&1 } && npm run -s selfcheck ) > $OUT/web.txt 2>&1
  if [[ $? == 0 ]]; then ok "browser-box harness: $(grep -E '^ +[0-9]+ passed' $OUT/web.txt | tr -s ' ')"
  else bad "browser-box harness (see build/test/web.txt)"; tail -8 $OUT/web.txt; fi
else skip "browser-box harness (Node not installed)"; fi

print "\n$pass passed, $fail failed, $skip skipped" | tee $OUT/summary.txt
[[ $fail == 0 ]]
