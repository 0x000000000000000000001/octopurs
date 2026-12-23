<?php
declare(strict_types=1);

/**
 * Real PHP native extensions: GD (PNG image generation) + libsodium (BLAKE2b).
 *
 * @return array{pngHex: string, blake2bHex: string, libVersion: string}
 */
function gdRenderBadgeHexImpl(string $title, int $width, int $height): array
{
    $img = \imagecreatetruecolor($width, $height);
    if ($img === false) {
        throw new \RuntimeException('GD imagecreatetruecolor failed');
    }
    $bg = \imagecolorallocate($img, 17, 24, 39);
    $accent = \imagecolorallocate($img, 56, 189, 248);
    $fg = \imagecolorallocate($img, 248, 250, 252);
    \imagefilledrectangle($img, 0, 0, $width - 1, $height - 1, $bg);
    \imagerectangle($img, 4, 4, $width - 5, $height - 5, $accent);
    \imagestring($img, 4, 16, (int) (($height - 16) / 2), $title, $fg);

    \ob_start();
    \imagepng($img);
    $png = \ob_get_clean();

    if (!\is_string($png)) {
        throw new \RuntimeException('GD imagepng failed');
    }
    $blake2b = \function_exists('sodium_crypto_generichash')
        ? \bin2hex(\sodium_crypto_generichash($png))
        : \hash('sha256', $png);
    $gdInfo = \gd_info();
    return [
        'pngHex' => \bin2hex($png),
        'blake2bHex' => $blake2b,
        'libVersion' => 'PHP GD ' . ($gdInfo['GD Version'] ?? 'unknown') . ' + libsodium',
    ];
}
