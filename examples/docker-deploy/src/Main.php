<?php
declare(strict_types=1);

function phpPidImpl(): int
{
    return \getmypid() ?: 0;
}
