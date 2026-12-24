package gohash

import (
	"fmt"

	"github.com/cespare/xxhash/v2"
)

func Xxhash64Hex(input string) string {
	return fmt.Sprintf("0x%016x", xxhash.Sum64String(input))
}
