#!/bin/zsh
# Voice-guided place test: several single knocks on each spot, spaced out, so we
# can check whether lid knocks can be told apart from knocks near the trackpad.
# Quit the mac-knock app first, or knocks will trigger its actions.
# Output: build/place.csv, build/place.log, build/place-phases.txt.
cd "${0:A:h}/.." || exit 1
mkdir -p build
: > build/place-phases.txt
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

step() {  # step <label> <spoken text> <silence ms>
  printf '%.2f %s\n' "$(( $(now) - START ))" "$1" >> build/place-phases.txt
  say -r 190 "$2 [[slnc $3]]"
}

say -r 190 "Get ready. Recording starts in 5 seconds. [[slnc 4000]]"
START=$(now)
./build/sensor-probe 85 build/place.csv 2> build/place.log &
PROBE=$!

step quiet     "Recording. Stay still."                                                        2000
step lidtop    "Knock on the back of the screen, near the top. Once every two seconds, until I say stop."    12000
step lidlow    "Stop. Now the back of the screen, near the hinge. Once every two seconds, until I say stop." 12000
step palm      "Stop. Now beside the trackpad. Once every two seconds, until I say stop."                    12000
step desk      "Stop. Now on the desk, next to the laptop. Once every two seconds, until I say stop."        12000
step end       "Stop. Done. Thank you."                                                        0

wait $PROBE
cat build/place.log
echo "== Steps (seconds after start)"
cat build/place-phases.txt
