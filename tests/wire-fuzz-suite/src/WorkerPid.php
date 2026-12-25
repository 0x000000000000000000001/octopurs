<?php
declare(strict_types=1);

function getPid(): int
{
    return \getmypid() ?: 0;
}
