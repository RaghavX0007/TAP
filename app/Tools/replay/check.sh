#!/bin/bash
# Regression check for the knock detector.
# Builds build/replay, then requires exactly the ground-truth gestures (pattern, place,
# first-knock time within ±0.15 s) on each labelled recording, and nothing at all on the
# still recordings, at two settings: medium for both places, and the user's choice
# (base low, lid medium). Low and high for both places are printed for information only.
# Then synthetic regression cases rebuilt from the user's live log (see regress below).
# A recording that is missing (build/ is not in git) is skipped with a note.
# Usage: app/Tools/replay/check.sh   (from anywhere; exit 0 = pass)

set -u
cd "$(dirname "$0")/../../.." || exit 2
TOLERANCE=0.15

# Expected gestures: "pattern place first-knock-time"; place "any" accepts either.
# Unless a USER list is given, the user's setting expects the same as medium.
EXPECT_knocks="single base 8.9
double base 14.1
triple base 19.7
single base 28.4"
# lid3 (19.9): the user didn't say where on the lid; its direction reads like a base knock.
EXPECT_lid="single lid 7.3
triple any 19.9
triple base 35.5
double base 48.4"
# Spaced single knocks. Near-hinge lid knocks fainter than the threshold are not promised.
EXPECT_place="single lid 7.65
single lid 10.41
single lid 12.52
single lid 14.30
single lid 15.99
single lid 17.74
single lid 19.48
single lid 21.15
single lid 32.18
single lid 38.28
single base 48.07
single base 49.61
single base 51.03
single base 52.61
single base 54.20
single base 55.73
single base 57.24
single base 64.91
single base 66.39
single base 68.01
single base 69.62
single base 71.18
single base 72.72
single base 74.27
single base 75.89"

swiftc -O -swift-version 5 app/Sources/Core.swift app/Sources/KnockDetector.swift \
    app/Tools/replay/main.swift -o build/replay || { echo "FAIL: build"; exit 1; }

# "single base 8.856" per detected gesture. gestures <file> <replay sensitivity args...>
gestures() { local f=$1; shift; build/replay "$f" "$@" | awk '$1 ~ /^(single|double|triple)$/ { print $1, $2, $4 }'; }
oneline() { awk 'NF { printf "%s:%s@%s  ", $1, $2, $3 }'; }

failed=0
matches() {   # matches <expected> <got>
    local n_got n_exp
    n_got=$(printf '%s\n' "$2" | grep -c .)
    n_exp=$(printf '%s\n' "$1" | grep -c .)
    [ "$n_got" -eq "$n_exp" ] && { [ "$n_exp" -eq 0 ] || paste -d' ' <(printf '%s\n' "$1") <(printf '%s\n' "$2") \
        | awk -v tol="$TOLERANCE" '{ d = $3 - $6; if (d < 0) d = -d
                                     if ($1 != $4 || ($2 != "any" && $2 != $5) || d > tol) bad = 1 } END { exit bad }'; }
}
verify() {   # verify <file> <label> <expected> <replay sensitivity args...>
    local file=$1 label=$2 expected=$3; shift 3
    local got; got=$(gestures "$file" "$@")
    if matches "$expected" "$got"; then
        echo "ok   $label: $(printf '%s\n' "$got" | oneline)"
    else
        echo "FAIL $label"
        echo "     expected: $(printf '%s\n' "$expected" | oneline)"
        echo "     got:      $(printf '%s\n' "$got" | oneline)"
        failed=1
    fi
}
check() {   # check <file> <expected at medium> [<expected for the user's setting>]
    local file=$1 expected=$2 user=${3-$2}
    if [ ! -f "$file" ]; then echo "skip: $file missing"; return; fi
    echo "== $file"
    verify "$file" "medium           " "$expected" --sensitivity medium
    verify "$file" "base low, lid med" "$user" --base-sensitivity low --lid-sensitivity medium
    for s in low high; do echo "     $s (info): $(gestures "$file" --sensitivity "$s" | oneline)"; done
}

check build/knocks.csv "$EXPECT_knocks"
check build/lid.csv "$EXPECT_lid"
check build/place.csv "$EXPECT_place"
check build/noroot.csv ""
check build/check.csv ""

# Synthetic regression cases from build/live2.log (groups the user knocked live). Each is
# rebuilt from real knock waveforms (the palm knock at 8.856 in knocks.csv, the lid-top knock
# at 19.475 in place.csv) on quiet background, at the logged gaps, with each knock's gain
# calibrated until the detector measures the logged peak. Checked at base low, lid medium.
regress() {
    if [ ! -f build/knocks.csv ] || [ ! -f build/place.csv ]; then echo "skip: synthetic cases (need knocks.csv, place.csv)"; return; fi
    local dir=build/kd-scratch/regress
    mkdir -p "$dir"
    python3 -I - "$dir" > "$dir/expect.txt" <<'PY' || { echo "FAIL synthetic case generator"; failed=1; return; }
import bisect, csv, re, subprocess, sys
out = sys.argv[1]
def load(p):
    rows = [[float(r["t"]), float(r["x"]), float(r["y"]), float(r["z"])] for r in csv.DictReader(open(p))]
    return rows, [r[0] for r in rows]
def template(p, onset):
    rows, T = load(p)
    i0, i1 = bisect.bisect_left(T, onset - 0.31), bisect.bisect_left(T, onset - 0.01)
    base = [sum(r[k] for r in rows[i0:i1]) / (i1 - i0) for k in (1, 2, 3)]
    a, b = bisect.bisect_left(T, onset - 0.011), bisect.bisect_left(T, onset + 0.7)
    return [[r[k] - base[k - 1] for k in (1, 2, 3)] for r in rows[a:b]]
TPL = {"base": (template("build/knocks.csv", 8.856), 0.0339), "lid": (template("build/place.csv", 19.475), 0.0385)}
bg, bgT = load("build/knocks.csv")
n = bisect.bisect_left(bgT, 8.0)
def write(path, place, gains, times):
    rs = [r[:] for r in bg[:n]]
    tpl = TPL[place][0]
    for g, t in zip(gains, times):
        s = bisect.bisect_left(bgT, t - 0.011)
        for j, d in enumerate(tpl):
            if s + j < n:
                for k in range(3): rs[s + j][k + 1] += d[k] * g
    with open(path, "w") as f:
        f.write("t,x,y,z\n")
        for r in rs: f.write("%.5f,%.5f,%.5f,%.5f\n" % tuple(r))
def case(name, place, peaks, gaps, expect):
    times = [1.0]
    for g in gaps: times.append(times[-1] + g)
    gains = [p / TPL[place][1] for p in peaks]
    path = f"{out}/{name}.csv"
    for _ in range(4):   # calibrate: the detector measures each knock on top of the others' ringing
        write(path, place, gains, times)
        log = subprocess.run(["build/replay", path, "--base-sensitivity", "low", "--lid-sensitivity", "medium", "--debug"],
                             capture_output=True, text=True).stdout
        got = [(float(m.group(1)), float(m.group(2))) for m in re.finditer(r"^\s*\S+\s+([\d.]+) hit[+-] .*?peak ([\d.]+)", log, re.M)]
        for i, t in enumerate(times):
            near = [pk for tt, pk in got if abs(tt - t) < 0.03]
            if near: gains[i] *= peaks[i] / near[0]
    write(path, place, gains, times)
    print(f"{name}|{expect}")
B, L = "base", "lid"
case("base-361.8", B, [0.0192, 0.0179, 0.0220], [0.225, 0.216], "triple base")
case("base-372.2", B, [0.0125, 0.0150, 0.0219], [0.210, 0.208], "triple base")
case("base-375.2", B, [0.0243, 0.0185, 0.0238], [0.238, 0.208], "triple base")
case("base-379.6", B, [0.0155, 0.0189, 0.0277], [0.238, 0.221], "triple base")
case("base-390.5", B, [0.0134, 0.0275, 0.0237], [0.242, 0.215], "triple base")
case("base-436.3", B, [0.0288, 0.0190, 0.0273], [0.229, 0.193], "triple base")
case("base-443.1", B, [0.0218, 0.0148, 0.0270], [0.239, 0.250], "triple base")
case("base-363.7", B, [0.0171, 0.0161, 0.0184], [0.232, 0.215], "")      # no knock reaches base low's 0.020
case("base-467.2", B, [0.0188], [], "")                                   # a single needs the full threshold
case("base-393.9", B, [0.0288, 0.0295, 0.0274], [0.303, 0.261], "triple base")   # slowest real triple
case("lid-343.9", L, [0.0133, 0.0091, 0.0090], [0.233, 0.190], "triple lid")
case("lid-346.3", L, [0.0113, 0.0108, 0.0165], [0.226, 0.223], "triple lid")
case("lid-340.6", L, [0.0397, 0.0347], [0.483], "double lid")            # slow double, 0.483 s
case("lid-255.6", L, [0.0416, 0.0398, 0.0513, 0.0249, 0.0498, 0.0267, 0.0289, 0.0210],
     [0.221, 0.491, 0.222, 0.419, 0.221, 0.480, 0.206], "double lid,double lid,double lid,double lid")
PY
    echo "== synthetic cases from live2.log (base low, lid medium)"
    local name exp got
    while IFS='|' read -r name exp; do
        got=$(build/replay "$dir/$name.csv" --base-sensitivity low --lid-sensitivity medium \
              | awk '$1 ~ /^(single|double|triple)$/ { printf "%s%s %s", sep, $1, $2; sep = "," }')
        if [ "$got" = "$exp" ]; then echo "ok   $name: ${got:-nothing}"
        else echo "FAIL $name: expected ${exp:-nothing}, got ${got:-nothing}"; failed=1; fi
    done < "$dir/expect.txt"
}
regress

[ "$failed" -eq 0 ] && echo "PASS" || echo "FAIL"
exit "$failed"
