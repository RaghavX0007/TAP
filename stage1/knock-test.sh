#!/bin/zsh
# Voice-guided knock test: records the accelerometer while macOS speaks each
# step, and logs when each step began so spikes can be matched to actions.
# Output: build/knocks.csv (samples), build/knocks.log (summary),
#         build/phases.txt (seconds after recording start, step name).
cd "${0:A:h}/.." || exit 1
mkdir -p build
: > build/phases.txt
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

step() {  # step <label> <spoken text> <silence ms>
  printf '%.2f %s\n' "$(( $(now) - START ))" "$1" >> build/phases.txt
  say -r 190 "$2 [[slnc $3]]"
}

say -r 190 "Get ready. Recording starts in 5 seconds. [[slnc 4000]]"
START=$(now)
./build/sensor-probe 55 build/knocks.csv 2> build/knocks.log &
PROBE=$!

step quiet       "Recording. Stay still."                                  2000
step single      "Knock once on the laptop, near the trackpad."            4000
step double      "Now knock twice, quickly."                               4000
step triple      "Now three times, quickly."                               4000
step table       "Now knock once on the table, next to the laptop."        4000
step typing      "Now type a sentence on the keyboard."                    7000
step trackpad    "Now tap the trackpad a few times."                       4000
step lift        "Now lift the laptop slightly and put it down."           4000
step end         "Done. Thank you."                                        0

wait $PROBE
cat build/knocks.log
echo "== Steps (seconds after start)"
cat build/phases.txt
