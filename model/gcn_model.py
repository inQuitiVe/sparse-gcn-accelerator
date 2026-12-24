#!/usr/bin/env python3
"""Bit-accurate model of the accelerator, and generator of its test data.

    gcn_model.py data --case wide --seed 1 --out build/wide_1
    gcn_model.py fp   --out build/fp            write operands for tb_fp16.v
    gcn_model.py fpcheck --out build/fp         check what tb_fp16.v computed

A test case holds the features X (100 x 32), the weights W (32 x 8) and the adjacency
matrix A (100 x 100, entries 0 or 1). The expected result is A * (X * W) in FP16,
accumulated in the same order as the hardware.
"""
import argparse
import math
import os
import random
import struct

NODES, FEATURES, OUTPUTS = 100, 32, 8


def to_float(bits):
    return struct.unpack('<e', struct.pack('<H', bits))[0]


def to_bits(value):
    return struct.unpack('<H', struct.pack('<e', value))[0]


# ---- FP16 arithmetic as in rtl/PE.v ------------------------------------------------

def _leading(frac):
    """Shift that moves the leading one of a subnormal fraction to bit 10."""
    return 11 - frac.bit_length()


def fp16_mul(a, b):
    sign = (a ^ b) & 0x8000
    if not a & 0x7fff or not b & 0x7fff:
        return 0
    total, product = 0, 1
    for x in (a, b):
        exp, frac = (x >> 10) & 31, x & 0x3ff
        shift = 0 if exp else _leading(frac)
        product *= (frac << shift) if shift else frac | 0x400
        total += (exp or 1) + 10 - shift
    top = product >> 21
    total += top
    if total > 65:
        return sign | 0x7bff                      # saturate at the largest finite value
    if total < 26:
        return 0
    if total < 36:
        return sign | product >> ((11 if top else 10) + 36 - total)
    return sign | (total - 35) << 10 | ((product >> (11 if top else 10)) & 0x3ff)


def fp16_add(a, b):
    if (b & 0x7fff) > (a & 0x7fff):
        a, b = b, a                               # a has the larger magnitude
    sign, exp = a & 0x8000, (a >> 10) & 31
    exp_b = (b >> 10) & 31
    big = (a & 0x3ff) | (0x400 if exp else 0)
    small = (b & 0x3ff) | (0x400 if exp_b else 0)
    diff = (exp or 1) - (exp_b or 1)
    if diff == 1:
        small = (small >> 1) + (small & 3 == 3)
    elif diff > 1:
        small = (small >> diff) + (((small >> (diff - 2)) & 7) in (3, 6, 7))
    if (a ^ b) & 0x8000 == 0:
        total = big + small
        if total >> 11 and exp == 30:
            return sign | 0x7bff                  # saturate at the largest finite value
        if total >> 11 and exp:
            return sign | (exp + 1) << 10 | ((total >> 1) + (total & 3 == 3)) & 0x3ff
        if total >> 10 and not exp:
            return sign | 1 << 10 | total & 0x3ff
        return sign | exp << 10 | total & 0x3ff
    total = big - small
    if not total:
        return 0
    lead = 11 - total.bit_length()
    if exp <= lead:                               # subnormal: exponent 0 weighs the same as 1
        return sign | (total << ((exp or 1) - 1)) & 0x3ff
    return sign | (exp - lead) << 10 | (total << lead) & 0x3ff


# ---- test cases --------------------------------------------------------------------

def any_fp16(rng):
    """Any finite FP16 bit pattern, as in the 2022 generator."""
    value = rng.randint(0, 2**16 - 2**11 - 1)
    return value if value < 31 << 10 else value + (1 << 10)


def build_case(case, rng):
    """Return X, W and A as lists of FP16 bit patterns (A holds 0 and 1)."""
    typical = case == 'typical'
    weight = (lambda: to_bits(rng.gauss(0, 0.25))) if typical else (lambda: any_fp16(rng))

    def feature():
        value = to_bits(rng.uniform(0.01, 1)) if typical else any_fp16(rng)
        return value or 0x3c00

    keep = {
        'wide': lambda i, k: rng.randrange(11) == 3,
        'typical': lambda i, k: rng.randrange(11) == 3,
        'dense': lambda i, k: True,
        'one_per_row': lambda i, k: k == (7 * i) % FEATURES,
        'half_rows': lambda i, k: i % 2 == 1 and rng.randrange(4) == 0,
        'few_rows': lambda i, k: i % 20 == 7 and rng.randrange(4) == 0,
        'only_first': lambda i, k: i == 0 and k == 0,
        'only_last': lambda i, k: i == NODES - 1 and k == FEATURES - 1,
        'full_graph': lambda i, k: rng.randrange(11) == 3,
        'directed': lambda i, k: rng.randrange(11) == 3,
        'all_zero': lambda i, k: False,
    }[case]
    X = [[feature() if keep(i, k) else 0 for k in range(FEATURES)] for i in range(NODES)]
    W = [[weight() for _ in range(OUTPUTS)] for _ in range(FEATURES)]
    A = [[0] * NODES for _ in range(NODES)]
    for i in range(NODES):
        for j in range(i):
            A[i][j] = A[j][i] = int(case == 'full_graph' or rng.randrange(21) == 3)
    if case == 'directed':                        # not symmetric, and nodes connected to themselves
        A = [[int(rng.randrange(21) == 3 or i == j) for j in range(NODES)] for i in range(NODES)]
    return X, W, A


def expected(X, W, A):
    xw = [[0] * OUTPUTS for _ in range(NODES)]
    out = [[0] * OUTPUTS for _ in range(NODES)]
    for i in range(NODES):
        for j in range(OUTPUTS):
            for k in range(FEATURES):
                if X[i][k]:
                    xw[i][j] = fp16_add(fp16_mul(W[k][j], X[i][k]), xw[i][j])
    for i in range(NODES):
        for k in range(NODES):
            if A[i][k]:
                for j in range(OUTPUTS):
                    out[i][j] = fp16_add(xw[k][j], out[i][j])
    return out


def write_case(case, seed, out):
    X, W, A = build_case(case, random.Random(f'{case}-{seed}'))
    gold = expected(X, W, A)
    words = []                                    # (i_cmd, 16-bit word), one pass per column pair
    for pair in range(0, OUTPUTS, 2):
        words.append((0, pair))
        words += [(0, W[k][j]) for j in (pair, pair + 1) for k in range(FEATURES)]
        for i in range(NODES):
            for k in range(FEATURES):
                if X[i][k]:
                    words += [(0, i << 8 | k), (0, X[i][k])]
        if case == 'all_zero':
            words += [(0, 0), (0, 0)]             # a pass needs at least one feature
        words[-1] = (1, words[-1][1])             # i_cmd marks the last feature
    os.makedirs(out, exist_ok=True)
    with open(f'{out}/input.mem', 'w') as f:
        f.writelines(f'{cmd}{word:04x}\n' for cmd, word in words)
    with open(f'{out}/golden.mem', 'w') as f:
        f.writelines(f'{gold[i][j]:04x}\n' for j in range(OUTPUTS) for i in range(NODES))
    with open(f'{out}/adjacency.vh', 'w') as f:
        for i, row in enumerate(A):
            f.write(f"assign adj[{i}] = 100'b{''.join(map(str, reversed(row)))};\n")
    nonzero = sum(1 for row in X for x in row if x)
    rows = sum(1 for row in X if any(row))
    info = dict(case=case, seed=seed, words=len(words), nonzero=nonzero, rows=rows,
                edges=sum(map(sum, A)) // 2)
    if case == 'typical':
        info['max_error'] = f'{relative_error(X, W, A, gold):.2e}'
    with open(f'{out}/info.txt', 'w') as f:
        f.write(' '.join(f'{k}={v}' for k, v in info.items()) + '\n')


def relative_error(X, W, A, gold):
    """Largest error against double precision, relative to the largest output."""
    fx, fw = ([[to_float(v) for v in row] for row in m] for m in (X, W))
    xw = [[sum(x * fw[k][j] for k, x in enumerate(row) if x) for j in range(OUTPUTS)] for row in fx]
    ref = [[sum(xw[k][j] for k in range(NODES) if row[k]) for j in range(OUTPUTS)] for row in A]
    peak = max(abs(v) for row in ref for v in row)
    return max(abs(to_float(gold[i][j]) - ref[i][j])
               for i in range(NODES) for j in range(OUTPUTS)) / peak


# ---- arithmetic units alone --------------------------------------------------------

FP_CASES = 200000


def write_operands(out):
    rng = random.Random(2022)
    os.makedirs(out, exist_ok=True)
    with open(f'{out}/operands.mem', 'w') as f:
        for n in range(FP_CASES):
            a = any_fp16(rng)
            b = any_fp16(rng)
            if n % 2:                             # close exponents, where adders are hardest
                b = b & 0x83ff | min(30, max(0, (a >> 10 & 31) + rng.randint(-3, 3))) << 10
            f.write(f'{a:04x}{b:04x}\n')


def check_operands(out):
    largest = to_float(0x7bff)
    stats = {'mul': [0, 0, 0.0], 'add': [0, 0, 0.0]}  # cases, model mismatches, worst error
    with open(f'{out}/results.mem') as f:
        for line in f:
            a, b, mul, add = (int(x, 16) for x in line.split())
            fa, fb = to_float(a), to_float(b)
            for name, got, model, exact in (('mul', mul, fp16_mul(a, b), fa * fb),
                                            ('add', add, fp16_add(a, b), fa + fb)):
                s = stats[name]
                s[0] += 1
                s[1] += got != model
                exact = max(-largest, min(largest, exact))
                scale = abs(exact) if name == 'mul' else max(abs(fa), abs(fb))
                unit = 2.0 ** max(-24, math.frexp(scale)[1] - 11)
                s[2] = max(s[2], abs(to_float(got) - exact) / unit)
    for name, (cases, wrong, worst) in stats.items():
        print(f'{name}: cases={cases} different_from_model={wrong} worst_error_ulp={worst:.2f}')
    limit = {'mul': 1.0, 'add': 2.0}              # the adder rounds twice, each time by less than 1
    if any(s[0] != FP_CASES or s[1] or s[2] > limit[n] for n, s in stats.items()):
        raise SystemExit('FAIL')
    print('PASS')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('data', 'fp', 'fpcheck'))
    parser.add_argument('--case', default='wide')
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--out', required=True)
    args = parser.parse_args()
    if args.command == 'data':
        write_case(args.case, args.seed, args.out)
    elif args.command == 'fp':
        write_operands(args.out)
    else:
        check_operands(args.out)
