from __future__ import annotations

import os


def getPid() -> int:
    return int(os.getpid())
