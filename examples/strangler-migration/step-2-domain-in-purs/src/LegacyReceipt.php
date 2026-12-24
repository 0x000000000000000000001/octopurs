<?php
declare(strict_types=1);

namespace LegacyReceipt;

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

function renderReceiptImpl(
    \LegacyOrderService $svc,
    string $orderId,
    string $customer,
    string $tier,
    int $subtotalCents,
    int $discountCents,
    int $vatCents,
    int $totalCents
): string {
    return $svc->renderReceipt(
        $orderId,
        $customer,
        $tier,
        $subtotalCents,
        $discountCents,
        $vatCents,
        $totalCents
    );
}
