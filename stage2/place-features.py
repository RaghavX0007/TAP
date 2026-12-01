"""Features of each spaced-out knock, grouped by spot, to see if spots can be told apart.

Usage: python3 -I stage2/place-features.py build/place.csv build/place-phases.txt

Finds knocks (jolt > 0.008 g, at least 0.5 s apart), labels each with its step,
and prints per knock:
  peak   strongest sample-to-sample jolt (g)
  x/y/z  share of ring energy (first 50 ms) along each sensor axis
  first  signed direction of the first swing (which way the laptop was pushed)
  bands  share of ring energy (first 190 ms) in 0-25 / 25-50 / 50+ Hz
  pk     strongest ring frequency (Hz)
"""
import csv, math, sys

t, x, y, z = [], [], [], []
for r in csv.DictReader(open(sys.argv[1])):
    t.append(float(r["t"])); x.append(float(r["x"])); y.append(float(r["y"])); z.append(float(r["z"]))
n = len(t); fs = (n - 1) / (t[-1] - t[0])
phases = [(float(a), b) for a, b in (l.split() for l in open(sys.argv[2]))]

def phase(tt):
    name = phases[0][1]
    for s, nm in phases:
        if tt >= s: name = nm
    return name

jolt = [0.0] + [math.dist((x[i], y[i], z[i]), (x[i-1], y[i-1], z[i-1])) for i in range(1, n)]
knocks, last = [], -9.0
for i in range(60, n - 200):
    if jolt[i] > 0.008 and t[i] - last > 0.5:
        knocks.append(i); last = t[i]

W = 150  # ~190 ms
rows = []
for on in knocks:
    on = max(on - 3, 60)
    base = [sum(a[on-55:on-5]) / 50 for a in (x, y, z)]
    sig = [[a[j] - base[k] for j in range(on, on + W)] for k, a in enumerate((x, y, z))]
    e = [sum(v * v for v in s[:40]) for s in sig]; et = sum(e) or 1
    firsti = max(range(10), key=lambda j: sum(s[j] ** 2 for s in sig))
    fv = [s[firsti] for s in sig]; fm = math.sqrt(sum(v * v for v in fv)) or 1
    E = []
    for kk in range(1, W // 2):
        tot = 0.0
        for s in sig:
            m = sum(s) / W
            re = sum((s[j] - m) * math.cos(2 * math.pi * kk * j / W) for j in range(W))
            im = sum((s[j] - m) * math.sin(2 * math.pi * kk * j / W) for j in range(W))
            tot += re * re + im * im
        E.append((kk * fs / W, tot))
    Et = sum(q for _, q in E) or 1
    b = [sum(q for f, q in E if lo <= f < hi) / Et for lo, hi in ((0, 25), (25, 50), (50, 400))]
    pk = max(E, key=lambda q: q[1])[0]
    peak = max(jolt[on:on + 40])
    rows.append((phase(t[on]), t[on], peak, [v / et for v in e], [v / fm for v in fv], b, pk))

print(f"{'spot':7s} {'time':>6s} {'peak':>6s}   x    y    z   first(x,y,z)        <25  25-50  50+   pk")
for sp, tt, pk_, sh, fv, b, pk in rows:
    print(f"{sp:7s} {tt:6.2f} {pk_:6.3f}  {sh[0]:.2f} {sh[1]:.2f} {sh[2]:.2f}  "
          f"({fv[0]:+.2f},{fv[1]:+.2f},{fv[2]:+.2f})  {b[0]*100:4.0f}% {b[1]*100:4.0f}% {b[2]*100:4.0f}%  {pk:4.0f}")
