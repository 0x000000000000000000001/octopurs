<?php
declare(strict_types=1);

require_once __DIR__ . '/LegacyOrderService.php';

$service = new LegacyOrderService('Acme Studio');

$orders = [
    ['ORD-1001', 'Ada Lovelace', 'vip', 'FR', 12000],
    ['ORD-1002', 'Grace Hopper', 'partner', 'US', 8000],
];

foreach ($orders as [$orderId, $customer, $tier, $country, $subtotalCents]) {
    $res = $service->processOrder($orderId, $customer, $tier, $country, $subtotalCents);
    echo "{$orderId} total={$res['totalCents']} discount={$res['discountCents']} vat={$res['vatCents']}\n";
    echo "{$res['html']}\n";
}
