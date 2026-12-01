"""Which way does each knock push the laptop? Compares lid, palm-rest and desk knocks.

Usage: python3 -I stage2/direction.py <file.csv> <label>@<time> [<label>@<time> ...]

For each knock time (within ~30 ms of the onset), prints:
  first   = unit vector of the first swing away from rest (signed: says which way it was pushed)
  axis    = main axis of the whole 40 ms ring (unsigned)
  share   = how much of the ring energy lies along x, y and z
"""
import csv, math, sys

t, x, y, z = [], [], [], []
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f):
        t.append(float(r["t"])); x.append(float(r["x"])); y.append(float(r["y"])); z.append(float(r["z"]))
n = len(t)

def idx(t0):
    lo, hi = 0, n
    while lo < hi:
        m = (lo + hi) // 2
        if t[m] < t0: lo = m + 1
        else: hi = m
    return min(lo, n - 1)

def unit(v):
    m = math.sqrt(sum(c * c for c in v)) or 1
    return tuple(c / m for c in v)

for arg in sys.argv[2:]:
    label, t0 = arg.split("@"); t0 = float(t0)
    i0 = idx(t0 - 0.03)
    # onset: first sample whose step from the previous one exceeds 0.005 g
    on = next(i for i in range(i0, idx(t0 + 0.05)) if
              math.dist((x[i], y[i], z[i]), (x[i-1], y[i-1], z[i-1])) > 0.005)
    b0, b1 = on - 45, on - 5          # rest: ~50 ms before onset
    base = tuple(sum(a[b0:b1]) / (b1 - b0) for a in (x, y, z))
    dev = [(x[i]-base[0], y[i]-base[1], z[i]-base[2]) for i in range(on - 2, on + 32)]
    # first swing: largest deviation within the first ~8 ms
    first = max(dev[:9], key=lambda d: math.sqrt(sum(c*c for c in d)))
    # whole ring: covariance main axis by power iteration
    C = [[sum(d[a]*d[b] for d in dev) for b in range(3)] for a in range(3)]
    v = (0.3, 0.5, 0.8)
    for _ in range(50):
        v = unit(tuple(sum(C[a][b]*v[b] for b in range(3)) for a in range(3)))
    tot = C[0][0] + C[1][1] + C[2][2]
    f = unit(first)
    print(f"{label:8s} {t[on]:7.3f}  first ({f[0]:+.2f},{f[1]:+.2f},{f[2]:+.2f})  "
          f"axis ({abs(v[0]):.2f},{abs(v[1]):.2f},{abs(v[2]):.2f})  "
          f"share x{C[0][0]/tot:.2f} y{C[1][1]/tot:.2f} z{C[2][2]/tot:.2f}")
