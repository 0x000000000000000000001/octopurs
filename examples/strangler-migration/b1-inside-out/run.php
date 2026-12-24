<?php
declare(strict_types=1);

// B1 (Inside-Out): The existing PHP host entrypoint stays untouched!
// Business pricing rules are compiled from PureScript (`src/Domain/Pricing.purs`)
// into native PHP via `phpurs` and called directly in-process, while HTML
// rendering still delegates to the untouched LegacyOrderService.php.
require_once __DIR__ . '/../step-0-legacy-php/LegacyOrderService.php';
require_once __DIR__ . '/.phpurs-out/Domain.Pricing/index.php';

$service = new LegacyOrderService('Acme Studio');

$orders = [
    ['ORD-1001', 'Ada Lovelace', 'vip', 'FR', 12000],
    ['ORD-1002', 'Grace Hopper', 'partner', 'US', 8000],
];

foreach ($orders as [$orderId, $customer, $tier, $country, $subtotalCents]) {
    $priced = $GLOBALS['Domain_Pricing_computePricingRaw'](
        $orderId,
        $customer,
        $tier,
        $country,
        $subtotalCents
    );
    $html = $service->renderReceipt(
        $priced->orderId,
        $priced->customer,
        $priced->tierLabel,
        $priced->subtotalCents,
        $priced->discountCents,
        $priced->vatCents,
        $priced->totalCents
    );
    echo "{$priced->orderId} total={$priced->totalCents} discount={$priced->discountCents} vat={$priced->vatCents}\n";
    echo "{$html}\n";
}
