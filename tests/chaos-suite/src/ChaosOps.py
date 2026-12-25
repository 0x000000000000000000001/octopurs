from __future__ import annotations

import os
import time


def getPid() -> int:
    return int(os.getpid())


def sleepMs(ms: int) -> None:
    if ms > 0:
        time.sleep(ms / 1000.0)


def sleepUs(us: int) -> None:
    if us > 0:
        time.sleep(us / 1_000_000.0)
