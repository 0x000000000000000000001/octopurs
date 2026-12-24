<?php
declare(strict_types=1);

/**
 * Original legacy PHP service (untouched throughout steps 0, 1, and 2).
 * Mixes business pricing rules (customer tiers, country VAT) with HTML receipt rendering.
 */
final class LegacyOrderService
{
    private string $brandName;

    public function __construct(string $brandName)
    {
        $this->brandName = $brandName;
    }

    /**
     * @return array{discountCents: int, netCents: int, vatCents: int, totalCents: int, html: string}
     */
    public function processOrder(
        string $orderId,
        string $customer,
        string $tier,
        string $country,
        int $subtotalCents
    ): array {
        $discountRate = match ($tier) {
            'vip' => 10,
            'partner' => 15,
            default => 0,
        };
        $discountCents = \intdiv($subtotalCents * $discountRate, 100);
        $netCents = $subtotalCents - $discountCents;

        $vatRate = match ($country) {
            'FR' => 20,
            'DE' => 19,
            default => 0,
        };
        $vatCents = \intdiv($netCents * $vatRate, 100);
        $totalCents = $netCents + $vatCents;

        $html = $this->renderReceipt(
            $orderId,
            $customer,
            $tier,
            $subtotalCents,
            $discountCents,
            $vatCents,
            $totalCents
        );

        return [
            'discountCents' => $discountCents,
            'netCents' => $netCents,
            'vatCents' => $vatCents,
            'totalCents' => $totalCents,
            'html' => $html,
        ];
    }

    public function renderReceipt(
        string $orderId,
        string $customer,
        string $tier,
        int $subtotalCents,
        int $discountCents,
        int $vatCents,
        int $totalCents
    ): string {
        $e = static fn(string $s): string => \htmlspecialchars($s, \ENT_QUOTES | \ENT_SUBSTITUTE, 'UTF-8');
        return "<receipt brand=\"{$e($this->brandName)}\""
            . " id=\"{$e($orderId)}\""
            . " customer=\"{$e($customer)}\""
            . " tier=\"{$e($tier)}\""
            . " subtotal=\"{$subtotalCents}\""
            . " discount=\"{$discountCents}\""
            . " vat=\"{$vatCents}\""
            . " total=\"{$totalCents}\"/>";
    }
}
