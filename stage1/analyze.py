"""Break a knock-test recording down by step.

Usage: python3 -I stage1/analyze.py build/knocks.csv build/phases.txt

For each step, shows the strongest movement and every distinct spike, using two
measures:
  move = distance from a slow (~0.1 s) baseline, in g (removes gravity)
  jolt = change between consecutive samples, in g (sharp hits score high,
         slow motion like lifting scores low)
"""
import csv
import sys

samples_path, phases_path = sys.argv[1], sys.argv[2]
t, x, y, z = [], [], [], []
with open(samples_path) as f:
    for row in csv.DictReader(f):
        t.append(float(row["t"]))
        x.append(float(row["x"]))
        y.append(float(row["y"]))
        z.append(float(row["z"]))

phases = []
with open(phases_path) as f:
    for line in f:
        start, name = line.split()
        phases.append((float(start), name))

move, jolt = [], []
bx, by, bz = x[0], y[0], z[0]
for i in range(len(t)):
    dt = max(t[i] - t[i - 1], 0) if i else 0
    a = min(dt / 0.1, 1)
    bx += a * (x[i] - bx)
    by += a * (y[i] - by)
    bz += a * (z[i] - bz)
    move.append(((x[i] - bx) ** 2 + (y[i] - by) ** 2 + (z[i] - bz) ** 2) ** 0.5)
    if i:
        jolt.append(((x[i] - x[i - 1]) ** 2 + (y[i] - y[i - 1]) ** 2 + (z[i] - z[i - 1]) ** 2) ** 0.5)
    else:
        jolt.append(0.0)

# Noise reference: the "quiet" step, after its spoken prompt (~1.5 s in).
quiet = [jolt[i] for i in range(len(t)) if phases[0][0] + 1.5 <= t[i] < phases[1][0]]
quiet.sort()
q99 = quiet[int(0.99 * len(quiet))] if quiet else 0.01
qmax = quiet[-1] if quiet else 0.01
print(f"quiet jolt: 99% below {q99:.4f} g, max {qmax:.4f} g")
threshold = max(4 * qmax, 0.01)
print(f"listing spikes with jolt above {threshold:.4f} g (4x quiet max), 60 ms apart\n")

for k, (start, name) in enumerate(phases):
    end = phases[k + 1][0] if k + 1 < len(phases) else t[-1]
    idx = [i for i in range(len(t)) if start <= t[i] < end]
    if not idx:
        continue
    peak_move = max(move[i] for i in idx)
    peak_jolt = max(jolt[i] for i in idx)
    spikes = []
    for i in sorted(idx, key=lambda i: -jolt[i]):
        if jolt[i] < threshold:
            break
        if all(abs(t[i] - s) > 0.06 for s, _, _ in spikes):
            spikes.append((t[i], jolt[i], move[i]))
    spikes.sort()
    print(f"{name:9s} {start:6.2f}-{end:6.2f}s  peak move {peak_move:.4f} g  peak jolt {peak_jolt:.4f} g  spikes: {len(spikes)}")
    for s, j, m in spikes[:20]:
        print(f"           {s:6.2f}s  jolt {j:.4f}  move {m:.4f}")
