<?php
declare(strict_types=1);

function getPid(): int
{
    return \getmypid() ?: 0;
}

function sleepMs(int $ms): void
{
    if ($ms > 0) {
        \usleep($ms * 1000);
    }
}

function sleepUs(int $us): void
{
    if ($us > 0) {
        \usleep($us);
    }
}
