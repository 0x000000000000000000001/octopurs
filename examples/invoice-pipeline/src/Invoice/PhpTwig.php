<?php
declare(strict_types=1);

/**
 * Idiomatic phpurs FFI: renders a clean HTML invoice using PHP's native string
 * and escaping primitives (stand-in for Twig / Blade / legacy PHP templates).
 *
 * @param array<int, object|array<string, mixed>> $items
 * @return array{html: string, engine: string}
 */
function phpRenderHtmlImpl(
    string $invoiceId,
    string $customer,
    string $country,
    string $vatNumber,
    array $items,
    int $subtotalCents,
    string $regimeLabel,
    int $taxCents,
    int $totalCents
): array {
    $e = static fn(string $s): string => \htmlspecialchars($s, \ENT_QUOTES | \ENT_SUBSTITUTE, 'UTF-8');
    $money = static fn(int $cents): string => \number_format($cents / 100.0, 2, '.', '');

    $rows = '';
    foreach ($items as $item) {
        $label = \is_array($item) ? (string) $item['label'] : (string) $item->label;
        $qty = \is_array($item) ? (int) $item['qty'] : (int) $item->qty;
        $unit = \is_array($item) ? (int) $item['unitCents'] : (int) $item->unitCents;
        $lineTotal = $qty * $unit;
        $rows .= "<tr><td>{$e($label)}</td><td>{$qty}</td><td>{$money($lineTotal)}</td></tr>";
    }

    $html = "<!doctype html><html><head><meta charset=\"utf-8\"><title>Invoice {$e($invoiceId)}</title></head>"
        . "<body><h1>Invoice {$e($invoiceId)}</h1>"
        . "<p>Customer: {$e($customer)} ({$e($country)}, VAT: {$e($vatNumber)})</p>"
        . "<table>{$rows}</table>"
        . "<p>Subtotal: {$money($subtotalCents)} | Tax [{$e($regimeLabel)}]: {$money($taxCents)} | Total: {$money($totalCents)}</p>"
        . "</body></html>";

    return [
        'html' => $html,
        'engine' => 'PHP ' . \PHP_VERSION . ' (phpurs)',
    ];
}
