#!/bin/zsh
# Voice-guided lid test: records the accelerometer while macOS speaks each
# step, so the detector can be tuned to accept lid and side knocks while still
# ignoring sliding the laptop and changing the screen angle.
# Quit the mac-knock app first, or knocks will trigger its actions.
# Output: build/lid.csv (samples), build/lid.log (summary),
#         build/lid-phases.txt (seconds after recording start, step name).
cd "${0:A:h}/.." || exit 1
mkdir -p build
: > build/lid-phases.txt
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

step() {  # step <label> <spoken text> <silence ms>
  printf '%.2f %s\n' "$(( $(now) - START ))" "$1" >> build/lid-phases.txt
  say -r 190 "$2 [[slnc $3]]"
}

say -r 190 "Get ready. Recording starts in 5 seconds. [[slnc 4000]]"
START=$(now)
./build/sensor-probe 80 build/lid.csv 2> build/lid.log &
PROBE=$!

step quiet      "Recording. Stay still."                                              2000
step lid1       "Knock once on the back of the screen."                               4000
step lid2       "Now knock twice on the back of the screen."                          4000
step lid3       "Now three times on the back of the screen."                          4000
step side       "Now knock once on the left side of the laptop, below the keyboard."  4000
step slow       "Now knock three times near the trackpad, slowly."                    5000
step typeknock  "Type a few words, then straight away knock twice near the trackpad." 7000
step angle      "Now tilt the screen back a little, then forward again."              5000
step slide      "Now slide the laptop a little on the desk, and back."                5000
step end        "Done. Thank you."                                                    0

wait $PROBE
cat build/lid.log
echo "== Steps (seconds after start)"
cat build/lid-phases.txt
