package receiptfmt

import "fmt"

func FormatLine(orderId string, digest string, totalCents int64) string {
	return fmt.Sprintf("[order] id=%s hash=%s total=%dc", orderId, digest, totalCents)
}
