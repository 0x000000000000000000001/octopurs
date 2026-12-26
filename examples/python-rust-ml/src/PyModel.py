from __future__ import annotations

import hashlib
import math
import statistics
import sys


def pyRuntimeVersion() -> str:
    v = sys.version_info
    return f"Python {v.major}.{v.minor}.{v.micro}"


def cosineScore(a: list[float], b: list[float]) -> float:
    n = min(len(a), len(b))
    if n == 0:
        return 0.0
    dot = sum(a[i] * b[i] for i in range(n))
    na = math.sqrt(sum(a[i] * a[i] for i in range(n)))
    nb = math.sqrt(sum(b[i] * b[i] for i in range(n)))
    if na == 0.0 or nb == 0.0:
        return 0.0
    return round(dot / (na * nb), 6)


def zScoreMax(xs: list[float]) -> float:
    if len(xs) < 2:
        return 0.0
    mean = statistics.fmean(xs)
    sd = statistics.pstdev(xs)
    if sd == 0.0:
        return 0.0
    return round(max(abs(x - mean) / sd for x in xs), 4)


def sha256Hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()
