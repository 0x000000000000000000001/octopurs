<?php
declare(strict_types=1);

namespace PhpSlug;

use Cocur\Slugify\Slugify;

function slugify(string $input): string
{
    static $engine = null;
    if ($engine === null) {
        $engine = new Slugify();
    }
    return $engine->slugify($input);
}
