#!/usr/bin/env python3
"""Writes the test vectors of the capacity fit (web/src/usageCapacity/).

Run in web/, with NumPy available, for example:

    nix-shell -p 'python3.withPackages (p: [ p.numpy ])' prettier \
      --run 'python3 scripts/generate-capacity-vectors.py &&
             prettier --write src/testing/usage-capacity-vectors.json'

This is the reference implementation of the model, independent of the
TypeScript one: cost = A(t) M_model(t) K_kind(t) D_model,kind(t) in percent of
the limit per MTok, fitted in logs by Levenberg-Marquardt on day grams. All
data is synthetic.

It does not search for breaks. Each case lists the breaks the scan test of
scan.ts is to find, and this fits them: fits, ranges, costs and day values are
checked given those breaks. For the scan it only computes, before any break, the
gain of every (variable, day) that may break, under the weights of the test.
The search itself and its p-values are left to the TypeScript tests. They rest
on a random generator and on stopping rules, so a port would repeat the same
code rather than check it against anything independent.

It departs from the original reference (greedy.py of the spike) where the plan
does or where that code was wrong:

- Input is a kind of its own, the reference kind is input or cache write, and
  kinds and cells without tokens are left out: its pseudo-inverse reports no
  error for them.
- Every factor of a returned fit, but the overall scale, is measurable. The
  original checked only the unbroken fit, newly added factors and the new break,
  so a factor could cross the cutoff when a break was added.
- A factor the others can reproduce has an infinite error, for the same reason
  as the first point.
- A suspect day is valued with the costs in force on its date, not with those of
  the nearest day with evidence.
- A cost cell without tokens in its segment is blank, even with tokens elsewhere.
- A token kind is active on a day with any of its tokens, a cell when its model
  is active and it has tokens. The original counted every day for a kind, and
  every active day of the model for a cell.
- No factor with a log beyond 7, break or not, is kept: the solver stops at 8.
"""
import copy
import json
import math

import numpy as np

KINDS = ["input", "cacheRead", "cacheWrite", "output"]
NK = len(KINDS)
CACHE_READ, OUTPUT = 1, 3
SEMAX, MINDAYS, MINACT = 0.5, 4, 3
LOGMAX = 7
Z80, DAY = 1.2816, 86400
# A factor keeping less than this share of its squared effect, after the others
# have reproduced what they can, is indistinguishable from them.
OWN_SHARE = 1e-8
REPS = 200


def token_count(day):
    return sum(t[k] for b in day["blocks"] for t in b["tokens"] for k in KINDS)


def is_fit_day(day):
    return not day["suspect"] and token_count(day) > 0


class Row:
    def __init__(self, wire_days):
        self.wire = [d for d in wire_days if is_fit_day(d)]
        self.days = np.array([round((d["start"] - self.wire[0]["start"]) / DAY) for d in self.wire])
        self.ix = np.array([i for i, d in enumerate(self.wire) for _ in d["blocks"]])
        self.y = np.array([b["rise"] for d in self.wire for b in d["blocks"]], float)
        names = []
        for d in self.wire:
            for b in d["blocks"]:
                names += [t["model"] for t in b["tokens"] if t["model"] not in names]
        X = np.zeros((len(self.y), len(names), NK))
        blocks = [b for d in self.wire for b in d["blocks"]]
        for n, b in enumerate(blocks):
            for t in b["tokens"]:
                X[n, names.index(t["model"])] += [t[k] / 1e6 for k in KINDS]
        share = X.sum((0, 2))
        order = sorted(range(len(names)), key=lambda m: -share[m])
        order = [m for m in order if share[m] > 0]
        self.names = [names[m] for m in order]
        self.X = X[:, order]
        self.n = len(self.y)
        self.finish()
        keep = [0] + [q for q in range(1, len(self.names)) if self.active[:, q].sum() >= MINACT]
        rest = [q for q in range(len(self.names)) if q not in keep]
        folded = self.X[:, keep].copy()
        folded[:, 0] += self.X[:, rest].sum(1)
        self.X = folded
        self.names = [self.names[q] for q in keep]
        self.finish()
        tot = self.X.sum((0, 1))
        self.tot = self.X.sum(0)
        self.ref = 0 if tot[0] > tot[2] else 2
        self.kk = [k for k in range(NK) if tot[k] > 0]
        self.set_noise(None)

    def finish(self):
        D = len(self.days)
        self.Xd = np.zeros((D,) + self.X.shape[1:])
        np.add.at(self.Xd, self.ix, self.X)
        c = self.Xd.sum(2)
        self.active = c / np.maximum(c.sum(1, keepdims=True), 1e-9) > 0.03

    @property
    def M(self):
        return len(self.names)

    @property
    def yd(self):
        return np.bincount(self.ix, self.y, len(self.days))

    def set_noise(self, p, day_scatter=0):
        """With day_scatter, the blocks of a day also share a relative error."""
        if p is None:
            x = self.X.sum((1, 2))
            p = np.zeros(self.n)
            bday = self.days[self.ix]
            for d in self.days:
                m = abs(bday - d) <= 3
                q = bday == d
                p[q] = x[q] * self.y[m].sum() / x[m].sum()
        p = np.maximum(p, 0.02)
        r2 = (self.y - p) ** 2
        best = None
        for b in (0, 0.05, 0.1, 0.2, 0.4, 0.8, 1.5):
            for s in (0, 0.05, 0.1, 0.2, 0.3, 0.5):
                v = 1 / 6 + b * p + (s * p) ** 2
                l = np.sum(np.log(v) + 5 * np.log(1 + r2 / v / 4))
                if best is None or l < best[0]:
                    best = (l, v)
        v = best[1]
        self.p, self.v, self.tau2 = p, v, day_scatter**2
        Z = self.X.reshape(self.n, -1)
        k = Z.shape[1]
        D = len(self.days)
        self.G = np.zeros((D, k, k))
        self.g = np.zeros((D, k))
        self.yy = np.zeros(D)
        np.add.at(self.G, self.ix, Z[:, :, None] * Z[:, None, :] / v[:, None, None])
        np.add.at(self.g, self.ix, Z * (self.y / v)[:, None])
        np.add.at(self.yy, self.ix, self.y**2 / v)
        # (V + tau^2 pp')^-1 of each day, by Sherman-Morrison.
        for d in range(D):
            q = self.ix == d
            w = p[q] / v[q]
            k_ = self.tau2 / (1 + self.tau2 * (w * p[q]).sum())
            along, rise = w @ Z[q], w @ self.y[q]
            self.G[d] -= k_ * np.outer(along, along)
            self.g[d] -= k_ * along * rise
            self.yy[d] -= k_ * rise**2

    def mask(self, var, t):
        S = np.zeros((len(self.days), self.M, NK))
        m = slice(None) if var[0] in "AK" else var[1]
        k = slice(None) if var[0] in "AM" else var[-1]
        S[t:, m, k] = 1
        return S.reshape(len(self.days), -1)

    def variables(self):
        out = [("A",)] + [("M", m) for m in range(1, self.M)] + [("K", k) for k in self.kk]
        if self.M > 1:
            out += [("D", m, k) for m in range(self.M) for k in self.kk if self.tot[m, k] > 0]
        return out


class Fit:
    def __init__(self, P, S, x, off, th, sse, H):
        self.P, self.S, self.x, self.off, self.th, self.sse, self.H = P, S, x, off, th, sse, H

    def se(self):
        d = np.sqrt(np.diag(self.H))
        out = np.full(len(d), np.inf)
        seen = np.flatnonzero(d > 0)
        C = self.H[np.ix_(seen, seen)] / np.outer(d[seen], d[seen])
        for j, i in enumerate(seen):
            rest = np.arange(len(seen)) != j
            others = np.linalg.pinv(C[np.ix_(rest, rest)], rcond=OWN_SHARE, hermitian=True)
            share = 1 - C[j, rest] @ others @ C[rest, j]
            # The variance of a factor is the inverse of the share it keeps.
            if share >= OWN_SHARE:
                out[i] = 1 / math.sqrt(share) / d[i]
        return out


def lm(R, P, W, off, x=None, iters=25):
    S = np.array([R.mask(v, t) for v, t in P])
    x = np.zeros(len(P)) if x is None else x.copy()
    GW = W[:, None, None] * R.G
    gW = W[:, None] * R.g
    yy = (W * R.yy).sum()

    def ev(x):
        th = np.exp(off + np.tensordot(x, S, 1))
        Gt = np.einsum("dij,dj->di", GW, th)
        return th, Gt, yy - 2 * (gW * th).sum() + (Gt * th).sum()

    th, Gt, e = ev(x)
    lam = 1e-3
    for _ in range(iters):
        B = S * th
        GB = np.einsum("dij,adj->adi", GW, B)
        H = np.einsum("adi,bdi->ab", B, GB)
        gr = (B * (gW - Gt)).sum((1, 2))
        ok = False
        for _ in range(8):
            dx = np.linalg.solve(H + lam * np.diag(np.diag(H) + 1e-3), gr)
            xn = np.clip(x + np.clip(dx, -1.5, 1.5), -8, 8)
            n = ev(xn)
            if n[2] <= e + 1e-12:
                ok = True
                break
            lam *= 8
        if not ok:
            break
        d = e - n[2]
        x = xn
        th, Gt, e = n
        lam = max(lam / 8, 1e-7)
        if d < 1e-3:
            break
    B = S * th
    H = np.einsum("adi,bdi->ab", B, np.einsum("dij,adj->adi", GW, B))
    return Fit(P, S, x, off, th, e, H)


def bases(R, K):
    out = [(("M", m), 0) for m in range(1, R.M)]
    if K is None:
        out += [(("K", k), 0) for k in R.kk if k != R.ref]
    return out


def start(R, W, K=None):
    off = np.zeros((len(R.days), R.M, NK))
    if K is not None:
        off += K
    off = off.reshape(len(R.days), -1)
    a0 = math.log(
        max((W * R.yd).sum(), 1e-9) / (W[:, None] * np.exp(off) * R.Xd.reshape(len(R.days), -1)).sum()
    )
    P = [(("A",), 0)] + bases(R, K)
    x = np.zeros(len(P))
    x[0] = a0
    while True:
        F = lm(R, P, W, off, x, 60)
        se = F.se()
        bad = [i for i in range(1, len(P)) if se[i] > SEMAX or abs(F.x[i]) > LOGMAX]
        if not bad:
            return F
        i = max(bad, key=lambda i: se[i])
        P = P[:i] + P[i + 1 :]
        x = np.delete(F.x, i) * 0
        x[0] = a0


def prune(R, F, W, start_x, iters):
    """Drops whole-history factors that cannot be measured, the worst first."""
    while True:
        se = F.se()
        bad = [
            i
            for i, (v, t) in enumerate(F.P)
            if i > 0 and t == 0 and (se[i] > SEMAX or abs(F.x[i]) > LOGMAX)
        ]
        if not bad:
            return F
        worst = max(bad, key=lambda i: se[i])
        P = F.P[:worst] + F.P[worst + 1 :]
        F = lm(R, P, W, F.off, np.array([start_x.get(p, 0.0) for p in P]), iters)


def settle(R, c, W, K):
    """The proposal as it would be kept, or None if a break of it is unusable."""
    start_x = dict(zip(c.P, c.x))
    miss = [p for p in bases(R, K) if p not in c.P]
    trials = [c.P + miss, c.P] if miss else [c.P]
    for P in trials:
        f = c if P == c.P else lm(R, P, W, c.off, np.array([start_x.get(p, 0.0) for p in P]), 40)
        f = prune(R, f, W, start_x, 40)
        if all(e <= SEMAX and abs(x) <= LOGMAX for e, x, (_, t) in zip(f.se(), f.x, f.P) if t > 0):
            return f
    return None


def used_days(R, var):
    """The days that say something about the variable."""
    if var[0] == "A":
        return np.ones(len(R.days), bool)
    if var[0] == "M":
        return R.active[:, var[1]]
    if var[0] == "K":
        return R.Xd[:, :, var[1]].sum(1) > 0
    return R.active[:, var[1]] & (R.Xd[:, var[1], var[2]] > 0)


def allowed(R, F, var):
    """The days the variable may break on, given the breaks it already has."""
    D = len(R.days)
    act = used_days(R, var)
    need = MINDAYS if var[0] == "A" else MINACT
    same = [0] + sorted(t for v, t in F.P if v == var and t) + [D]
    out = []
    for t in range(1, D):
        i = max(z for z in same if z <= t)
        j = min(z for z in same if z > t)
        if (
            act[t]
            and i != t
            and act[i:t].sum() >= need
            and act[t:j].sum() >= need
            and t - i >= MINDAYS
            and j - t >= MINDAYS
        ):
            out.append(t)
    return out


def scan_gains(R, K):
    """G^2 / schur of every allowed break, before any break, as the test weighs.

    An approximation of the gain: the day error in G and schur is proportional
    to the rise the weights were built from, that in the residual moments to
    the rise of the current fit.
    """
    R = copy.copy(R)
    R.set_noise(None)
    F = start(R, np.ones(len(R.days)), K)
    T = copy.copy(R)
    T.set_noise(None, floor_s(R, F))
    W = np.ones(len(R.days))
    F = lm(T, F.P, W, F.off, F.x, 25)
    D = len(T.days)
    # The observed residuals: each day's relative error is taken in logs.
    moments = np.zeros_like(T.g)
    X = T.X.reshape(T.n, -1)
    for d in range(D):
        q = T.ix == d
        p = X[q] @ F.th[d]
        v, y = T.v[q], T.y[q]
        info = (p**2 / v).sum()
        effect = (p / v * (y - p)).sum() / info
        sd = math.sqrt(T.tau2 + 1 / info)
        z = math.log(max(1 + effect, 0.01)) / sd
        rest = y - p * (1 + effect)
        moments[d] = ((z * sd / (1 + T.tau2 * info) * p + rest) / v) @ X[q]
    B = F.S * F.th
    Hi = np.linalg.pinv(F.H)
    g = (B * moments).sum((1, 2))
    out = []
    for var in T.variables():
        b = T.mask(var, 0) * F.th
        Gb = np.einsum("dij,dj->di", T.G, b)
        for t in allowed(T, F, var):
            c = np.einsum("adi,di->a", B[:, t:], Gb[t:])
            schur = (b[t:] * Gb[t:]).sum() - c @ Hi @ c
            G = (b[t:] * moments[t:]).sum() - c @ Hi @ g
            gain = G**2 / schur if schur > 1 else 0
            out.append({"variable": variable(T, var), "at": T.wire[t]["start"], "gain": float(gain)})
    return out


def cal(e, q):
    x = np.sort(np.sqrt(np.maximum(0, (e / Z80) ** 2 - q)))
    n = len(x)
    return x[min(n - 1, math.ceil(0.8 * (n + 1)) - 1)]


def predicted(R, th):
    return (th * R.Xd.reshape(len(R.days), -1)).sum(1)


def floor_s(R, F):
    C = predicted(R, F.th)
    y = R.yd
    ok = (y >= 1) & (C > 0)
    t = R.days
    e, q = [], []
    for i in np.flatnonzero(ok):
        m = ok & (abs(t - t[i]) <= 3)
        m[i] = False
        if y[m].sum() >= 10:
            e.append(math.log(C[i] / y[i] / (C[m].sum() / y[m].sum())))
            q.append(1 / 6 / y[i] ** 2)
    return cal(np.array(e), np.array(q)) if len(e) >= 5 else 0.1


def with_breaks(R, W, K, breaks):
    F = start(R, W, K)
    for b in breaks:
        F = settle(R, lm(R, F.P + [b], W, F.off, np.r_[F.x, 0], 15), W, K)
        assert F is not None, f"unmeasurable break {b}"
    F.log = breaks
    return F


def fitall(R, K=None, breaks=()):
    """Two rounds: the noise weights of the second come from the first fit."""
    W = np.ones(len(R.days))
    R.set_noise(None)
    first = with_breaks(R, W, K, list(breaks))
    R.set_noise((R.X.reshape(R.n, -1) * first.th[R.ix]).sum(1))
    return with_breaks(R, W, K, list(breaks))


def kinds(F):
    k = np.zeros(NK)
    for (v, t), x in zip(F.P, F.x):
        if v[0] == "K" and t == 0:
            k[v[1]] = x
    return k


def measures(F):
    return all((("K", k), 0) in F.P for k in (CACHE_READ, OUTPUT))


def borrow(siblings):
    """No sibling of the cases has a break."""
    best = None
    for wire in siblings:
        if sum(map(is_fit_day, wire["days"])) < 10:
            continue
        A = Row(wire["days"])
        F = fitall(A)
        if not measures(F) or any(v[0] in "KD" for v, t in F.log):
            continue
        se = F.se()[F.P.index((("K", OUTPUT), 0))]
        if best is None or se < best[0]:
            best = (se, A, F, wire["id"])
    return best


def effect(v, x):
    return math.exp(-x) if v[0] == "A" else math.exp(x)


def variable(R, v):
    if v[0] == "A":
        return {"type": "allowance"}
    if v[0] == "M":
        return {"type": "model", "model": R.names[v[1]]}
    if v[0] == "K":
        return {"type": "tokenKind", "kind": KINDS[v[1]]}
    return {"type": "cell", "model": R.names[v[1]], "kind": KINDS[v[2]]}


def day_ranges(points):
    """points: (calendar day, segment, rise, pieces, value). Returns ranges and scatter."""
    clean = [p for p in points if not p["suspect"]]
    e, q = [], []
    for p in clean:
        near = [
            o
            for o in clean
            if o is not p and o["segment"] == p["segment"] and abs(o["day"] - p["day"]) <= 3
        ]
        rise = sum(o["rise"] for o in near)
        if rise >= 10:
            e.append(math.log(p["value"] / (sum(o["value"] * o["rise"] for o in near) / rise)))
            q.append(p["pieces"] / 6 / p["rise"] ** 2)
    s = cal(np.array(e), np.array(q)) if len(e) >= 10 else 0
    out = []
    for p in points:
        spread = math.exp(Z80 * math.sqrt(p["pieces"] / 6 / p["rise"] ** 2 + s * s))
        out.append({"start": p["start"], "value": p["value"], "range": [p["value"] / spread, p["value"] * spread]})
    return out


def fit_response(response, breaks):
    """breaks: (variable, day index), in the order the scan finds them."""
    wire_days = response["row"]["days"]
    R = Row(wire_days)
    F = fitall(R, breaks=breaks)
    source = None if measures(F) else borrow(response["siblings"])
    K = kinds(source[2]) if source else None
    if source:
        F = fitall(R, K, breaks)
    gains = scan_gains(R, K)
    D = len(R.days)
    mix = (R.tot / R.tot.sum()).ravel()
    level = lambda th: 1 / (th @ mix)
    cuts = sorted({t for v, t in F.P})
    starts = [R.wire[t]["start"] for t in cuts]

    rng = np.random.default_rng(4)
    draw = lambda R: rng.multinomial(len(R.days), np.ones(len(R.days)) / len(R.days)).astype(float)
    day_tokens = R.Xd.sum((1, 2))
    ends = cuts[1:] + [D]

    def raw_levels(w):
        """MTok per point of each segment's days; None without any rise."""
        out = []
        for a, b in zip(cuts, ends):
            rise = (w[a:b] * R.yd[a:b]).sum()
            out.append(float((w[a:b] * day_tokens[a:b]).sum() / rise) if rise > 0 else None)
        return out

    X, T, U = [], [], []
    for _ in range(REPS):
        off = F.off
        if source:
            _, A, FA, _ = source
            sampled = kinds(lm(A, FA.P, draw(A), FA.off, FA.x, 12))
            off = np.tile(np.tile(sampled, R.M), (D, 1))
        w = draw(R)
        f = lm(R, F.P, w, off, F.x, 12)
        U.append(raw_levels(w))
        X.append(f.x)
        T.append(f.th)
    X, T = np.array(X), np.array(T)
    levels = level(T)[:, cuts]
    lo, hi = np.quantile(levels, [0.1, 0.9], axis=0)

    segments = [
        {"start": starts[i], "level": float(level(F.th)[t]), "range": [float(lo[i]), float(hi[i])]}
        for i, t in enumerate(cuts)
    ]
    for i, (segment, value) in enumerate(zip(segments, raw_levels(np.ones(D)))):
        samples = [u[i] for u in U if u[i] is not None]
        segment["raw"] = value
        segment["rawRange"] = None if value is None else [float(q) for q in np.quantile(samples, [0.1, 0.9])]
    changes = []
    for v, t in sorted(F.log, key=lambda l: l[1]):
        i = F.P.index((v, t))
        ends = sorted(effect(v, x) for x in np.quantile(X[:, i], [0.1, 0.9]))
        changes.append({"at": R.wire[t]["start"], "variable": variable(R, v), "factor": effect(v, F.x[i]), "range": ends})

    base = {v for v, t in F.P if t == 0}
    provider = source[1] if source else R
    if source:
        base |= {v for v, t in source[2].P if t == 0 and v[0] == "K"}
    th = F.th[-1].reshape(-1, NK)
    tl, th_ = [q.reshape(-1, NK) for q in np.quantile(T[:, -1], [0.1, 0.9], axis=0)]
    in_segment = R.Xd[cuts[-1] :].sum(0)
    costs = []
    for m, name in enumerate(R.names):
        cells = {}
        for k, kind in enumerate(KINDS):
            if R.tot[m, k] <= 0:
                cells[kind] = {"unusable": "noTokens"}
            elif in_segment[m, k] <= 0:
                cells[kind] = {"unusable": "noTokensInSegment"}
            elif (m and ("M", m) not in base) or (k != provider.ref and ("K", k) not in base):
                cells[kind] = {"unusable": "notMeasurable"}
            elif th_[m, k] > 4 * tl[m, k]:
                cells[kind] = {"unusable": "rangeTooWide"}
            else:
                cells[kind] = {"value": float(1 / th[m, k]), "range": [float(1 / th_[m, k]), float(1 / tl[m, k])]}
        costs.append({"model": name, "cells": cells})

    points = []
    for d in wire_days:
        rise = sum(b["rise"] for b in d["blocks"])
        count = token_count(d)
        if rise <= 0 or count <= 0:
            continue
        at = round((d["start"] - R.wire[0]["start"]) / DAY)
        # The costs of the segment the date falls in.
        i = max(t for t, s in zip(cuts, starts) if t == 0 or s <= d["start"])
        cells = F.th[i].reshape(-1, NK)
        cost = sum(
            t[k] / 1e6 * cells[R.names.index(t["model"]) if t["model"] in R.names else 0, q]
            for b in d["blocks"]
            for t in b["tokens"]
            for q, k in enumerate(KINDS)
        )
        points.append(
            {
                "start": d["start"],
                "day": at,
                "segment": sum(s <= d["start"] for s in starts[1:]),
                "rise": rise,
                "pieces": d["pieces"],
                "suspect": d["suspect"],
                "value": float(cost * level(F.th[i]) / rise),
                "raw": token_count(d) / 1e6 / rise,
            }
        )

    days = day_ranges(points)
    for day, raw in zip(days, day_ranges([{**p, "value": p["raw"]} for p in points])):
        day["raw"], day["rawRange"] = raw["value"], raw["range"]

    return {
        "models": R.names,
        "borrowedFrom": source[3] if source else None,
        "kindRatios": None if K is None else [float(k) for k in K],
        "gains": gains,
        "segments": segments,
        "changes": changes,
        "costs": costs,
        "days": days,
    }


# Synthetic data. Costs are in percent of the limit per MTok.
COSTS = {"input": 0.4, "cacheRead": 0.02, "cacheWrite": 0.5, "output": 2}
VOLUME = {"input": 0.5, "cacheRead": 300, "cacheWrite": 10, "output": 2}
MONDAY = 1_800_000_000 // DAY * DAY


def synthetic_row(
    seed,
    days,
    row_id="five_hour",
    models=("opus",),
    model_costs=(1,),
    volume=VOLUME,
    spread=0.6,
    noise=0.06,
    changes=(),
    suspect=(),
):
    """changes: (day, allowance factor or None, {kind: cost factor})."""
    rng = np.random.default_rng(seed)
    out = []
    reading = rng.random()
    for day in range(days):
        costs = dict(COSTS)
        allowance = 1
        for at, grant, kind_factors in changes:
            if day >= at:
                allowance *= grant or 1
                for kind, f in kind_factors.items():
                    costs[kind] *= f
        day_scale = math.exp(rng.normal(0, 0.3))
        day_noise = math.exp(rng.normal(0, noise))
        shares = rng.dirichlet(np.full(len(models), 1.5))
        blocks = []
        for _ in range(int(rng.integers(2, 5))):
            tokens = []
            percent = 0
            kind_scale = {k: math.exp(rng.normal(0, spread)) for k in KINDS}
            for model, model_cost, share in zip(models, model_costs, shares):
                counts = {
                    k: int(volume.get(k, 0) * 1e6 * day_scale * kind_scale[k] * share / 3) for k in KINDS
                }
                if not any(counts.values()):
                    continue
                tokens.append({"model": model, **counts})
                percent += sum(counts[k] / 1e6 * costs[k] for k in KINDS) * model_cost
            previous = math.floor(reading)
            reading += percent * day_noise / allowance
            blocks.append({"rise": math.floor(reading) - previous, "tokens": sorted(tokens, key=lambda t: t["model"])})
        out.append(
            {
                "start": MONDAY + day * DAY,
                "end": MONDAY + (day + 1) * DAY,
                "pieces": int(rng.integers(1, 3)),
                "suspect": day in suspect,
                "origin": "live",
                "blocks": blocks,
            }
        )
    return {"account": "synthetic", "id": row_id, "label": row_id, "days": out}


def response(row, siblings=()):
    return {"to": row["days"][-1]["end"], "next": row["days"][-1]["end"] + 10800, "row": row, "siblings": list(siblings)}


# Kinds moving together leave their ratios unmeasurable.
LOCKSTEP = dict(spread=0.02, noise=0.03)
CODEX = {"input": 30, "cacheRead": 600, "output": 3}


ALLOWANCE = ("A",)


def cases():
    """name -> (response, breaks as (variable, day index))."""
    return {
        "noChange": (response(synthetic_row(11, 30)), []),
        "allowanceDoubled": (response(synthetic_row(12, 30, changes=[(16, 2, {})])), [(ALLOWANCE, 16)]),
        "cacheWriteHalved": (
            response(synthetic_row(13, 34, spread=0.9, noise=0.04, changes=[(17, None, {"cacheWrite": 0.5})])),
            [(("K", KINDS.index("cacheWrite")), 17)],
        ),
        "secondModel": (
            response(synthetic_row(14, 32, models=("opus", "fable"), model_costs=(1, 3), suspect=(9,))),
            [],
        ),
        "twoAllowanceChanges": (
            response(synthetic_row(15, 45, changes=[(14, 2, {}), (30, 0.6, {})])),
            [(ALLOWANCE, 14), (ALLOWANCE, 30)],
        ),
        "borrowedRatios": (
            response(
                synthetic_row(16, 24, row_id="seven_day", **LOCKSTEP),
                [synthetic_row(17, 30, spread=0.9, noise=0.03)],
            ),
            [],
        ),
        "kindWithoutTokens": (response(synthetic_row(18, 30, row_id="codex:primary", volume=CODEX)), []),
    }


if __name__ == "__main__":
    vectors = [
        {"name": name, "response": r, "expected": fit_response(r, breaks)}
        for name, (r, breaks) in cases().items()
    ]
    with open("src/testing/usage-capacity-vectors.json", "w") as f:
        json.dump(vectors, f, default=float)
        f.write("\n")
    for v in vectors:
        e = v["expected"]
        print(
            v["name"],
            e["models"],
            e["borrowedFrom"],
            [(round(s["level"], 2)) for s in e["segments"]],
            [(c["variable"], (c["at"] - MONDAY) // DAY, round(c["factor"], 3)) for c in e["changes"]],
            {k: c.get("unusable", "ok") for k, c in e["costs"][0]["cells"].items()},
        )
