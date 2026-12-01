"""Compare knock events with lift/set-down: what tells them apart besides jolt?"""
import csv, sys, math

t, x, y, z = [], [], [], []
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f):
        t.append(float(r["t"])); x.append(float(r["x"])); y.append(float(r["y"])); z.append(float(r["z"]))
n = len(t)
jolt = [0.0] + [math.dist((x[i], y[i], z[i]), (x[i-1], y[i-1], z[i-1])) for i in range(1, n)]
jx = [0.0] + [abs(x[i]-x[i-1]) for i in range(1, n)]
jy = [0.0] + [abs(y[i]-y[i-1]) for i in range(1, n)]
jz = [0.0] + [abs(z[i]-z[i-1]) for i in range(1, n)]

def idx(t0):  # first sample at or after t0
    lo, hi = 0, n
    while lo < hi:
        m = (lo+hi)//2
        if t[m] < t0: lo = m+1
        else: hi = m
    return min(lo, n-1)

def mean_vec(a, b):
    i, j = idx(a), idx(b)
    k = max(j-i, 1)
    return (sum(x[i:j])/k, sum(y[i:j])/k, sum(z[i:j])/k)

def angle(u, v):
    d = sum(p*q for p, q in zip(u, v)) / (math.hypot(*u)*math.hypot(*v))
    return math.degrees(math.acos(max(-1, min(1, d))))

# Group spikes (jolt > 0.01 g) into events: gaps > 150 ms start a new event.
TH = 0.01
peaks = [i for i in range(n) if jolt[i] > TH]
events, cur = [], []
for i in peaks:
    if cur and t[i] - t[cur[-1]] > 0.15:
        events.append(cur); cur = []
    cur.append(i)
if cur: events.append(cur)

phases = [(float(a), b) for a, b in (l.split() for l in open(sys.argv[2]))]
def phase(tt):
    name = phases[0][1]
    for s, nm in phases:
        if tt >= s: name = nm
    return name

print(f"{'step':8s} {'time':>6s} {'hits':>4s} {'len ms':>6s} {'peak':>6s} "
      f"{'pre300':>7s} {'pre1s':>7s} {'tilt°':>6s} {'slow g':>7s} {'axis z%':>7s}")
for ev in events:
    a, b = t[ev[0]], t[ev[-1]]
    # sub-hits: spikes separated by > 60 ms
    hits = []
    for i in ev:
        if not hits or t[i] - t[hits[-1]] > 0.06:
            hits.append(i)
        elif jolt[i] > jolt[hits[-1]]:
            hits[-1] = i
    peak = max(jolt[i] for i in ev)
    pre300 = max(jolt[idx(a-0.3):idx(a-0.02)] or [0])     # stillness right before
    pre1 = max(jolt[idx(a-1.0):idx(a-0.02)] or [0])
    tilt = angle(mean_vec(a-0.6, a-0.3), mean_vec(b+0.3, b+0.6))  # orientation change
    # slow movement: gravity-direction drift in 1 s around the event (low-pass ~20 Hz)
    i0, i1 = idx(a-0.5), idx(b+0.5)
    lp, slow = None, 0.0
    base = mean_vec(a-0.8, a-0.5)
    for i in range(i0, i1):
        v = (x[i], y[i], z[i])
        lp = v if lp is None else tuple(p + 0.05*(q-p) for p, q in zip(lp, v))
        slow = max(slow, math.dist(lp, base))
    sx, sy, sz = sum(jx[i] for i in ev), sum(jy[i] for i in ev), sum(jz[i] for i in ev)
    zpct = 100*sz/(sx+sy+sz)
    print(f"{phase(a):8s} {a:6.2f} {len(hits):4d} {1000*(b-a):6.0f} {peak:6.3f} "
          f"{pre300:7.4f} {pre1:7.4f} {tilt:6.2f} {slow:7.4f} {zpct:7.0f}")
