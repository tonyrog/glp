# 3D Life (26 neighbours, survive lo..hi, birth b): a pattern in an n^3 box that
# after p generations is itself moved by (dx,dy,dz).  Writes DIMACS CNF and a
# map from variable to (t,x,y,z).  Neighbour counts: one sequential counter
# per cell, shared by the survive and birth tests.
#   python3 life3cnf.py n p dx dy dz lo hi b out.cnf [extra]
# extra: "sym" = pattern symmetric under (x,y,z) -> (y,z,x)
import sys, itertools
n, p, dx, dy, dz, lo, hi, b = map(int, sys.argv[1:9]); out = sys.argv[9]
sym = len(sys.argv) > 10 and sys.argv[10] == "sym"
nv = 0; cls = []
def new():
    global nv; nv += 1; return nv
S = {}
def inside(x, y, z): return 0 <= x < n and 0 <= y < n and 0 <= z < n
for t in range(p + 1):
    for x, y, z in itertools.product(range(n), repeat=3):
        S[t, x, y, z] = new()
FALSE = new(); cls.append([-FALSE])
def s(t, x, y, z): return S.get((t, x, y, z), FALSE)
K = max(hi, b) + 1
def counter(xs):
    # r[j] = at least j of xs, j = 1..K, as literals
    prev = [None] * (K + 1)          # prev[j] literal or True/False
    prev[0] = True
    for j in range(1, K + 1): prev[j] = False
    for xi in xs:
        if xi == FALSE: continue
        cur = [True] + [None] * K
        for j in range(1, K + 1):
            a, c = prev[j], prev[j - 1]
            if a is False and c is False: cur[j] = False; continue
            r = new(); cur[j] = r
            # r <-> a | (c & xi)
            if a is True: cls.append([r]); continue
            if a is not False: cls.append([-a, r]); 
            if c is True: cls.append([-xi, r])
            elif c is not False: cls.append([-c, -xi, r])
            # r -> a | c ; r -> a | xi
            A = [] if a is False else [a]
            if c is not True: cls.append([-r] + A + ([] if c is False else [c]))
            cls.append([-r] + A + [xi])
        prev = cur
    return prev
def lit_ge(r, j):
    return r[j] if j <= K else False
def eq_and(out, lits):
    # out <-> AND(lits); lits may be True/False
    if any(l is False for l in lits): cls.append([-out]); return
    ls = [l for l in lits if l is not True]
    for l in ls: cls.append([-out, l])
    cls.append([out] + [-l for l in ls])
nb = [d for d in itertools.product((-1, 0, 1), repeat=3) if d != (0, 0, 0)]
for t in range(p):
    for x, y, z in itertools.product(range(-1, n + 1), repeat=3):
        xs = [s(t, x + u, y + v, z + w) for u, v, w in nb]
        if all(q == FALSE for q in xs) and s(t, x, y, z) == FALSE:
            continue
        r = counter(xs)
        me = s(t, x, y, z); nxt = s(t + 1, x, y, z)
        neg = lambda l: (not l) if isinstance(l, bool) else -l
        sv = new(); bi = new()
        eq_and(sv, [me if me != FALSE else False, lit_ge(r, lo), neg(lit_ge(r, hi + 1))])
        eq_and(bi, [(-me) if me != FALSE else True, lit_ge(r, b), neg(lit_ge(r, b + 1))])
        # nxt <-> sv | bi
        cls.append([-sv, nxt]); cls.append([-bi, nxt]); cls.append([-nxt, sv, bi])
for x, y, z in itertools.product(range(-1, n + 1), repeat=3):
    a, c = s(0, x, y, z), s(p, x + dx, y + dy, z + dz)
    cls.append([-a, c]); cls.append([a, -c])
cls.append([S[0, x, y, z] for x, y, z in itertools.product(range(n), repeat=3)])
if sym:
    for x, y, z in itertools.product(range(n), repeat=3):
        a, c = S[0, x, y, z], S[0, y, z, x]
        cls.append([-a, c]); cls.append([a, -c])
with open(out, "w") as f:
    f.write("p cnf %d %d\n" % (nv, len(cls)))
    for c in cls: f.write(" ".join(map(str, c)) + " 0\n")
with open(out + ".map", "w") as f:
    for (t, x, y, z), v in S.items():
        if t == 0: f.write("%d %d %d %d\n" % (v, x, y, z))
print("vars", nv, "clauses", len(cls))
