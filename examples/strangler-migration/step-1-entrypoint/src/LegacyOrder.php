<?php
declare(strict_types=1);

namespace LegacyOrder;

function loadLegacyClass(): void
{
    if (\class_exists(\LegacyOrderService::class, false)) {
        return;
    }
    $dir = __DIR__;
    for ($i = 0; $i < 8; $i++) {
        $candidate = $dir . '/step-0-legacy-php/LegacyOrderService.php';
        if (\is_file($candidate)) {
            require_once $candidate;
            return;
        }
        $parent = \dirname($dir);
        if ($parent === $dir) {
            break;
        }
        $dir = $parent;
    }
    throw new \RuntimeException('Could not locate step-0-legacy-php/LegacyOrderService.php');
}

function bootServiceImpl(string $brandName): \LegacyOrderService
{
    loadLegacyClass();
    return new \LegacyOrderService($brandName);
}

/**
 * @return array{discountCents: int, netCents: int, vatCents: int, totalCents: int, html: string}
 */
function processOrderImpl(
    \LegacyOrderService $svc,
    string $orderId,
    string $customer,
    string $tier,
    string $country,
    int $subtotalCents
): array {
    return $svc->processOrder($orderId, $customer, $tier, $country, $subtotalCents);
}
