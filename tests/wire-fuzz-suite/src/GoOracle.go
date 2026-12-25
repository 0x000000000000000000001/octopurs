package gooracle

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"math"
	"strconv"
	"strings"
)

func Float64BitsHex(x float64) string {
	return fmt.Sprintf("%016x", math.Float64bits(x))
}

func FromFloat64BitsHex(s string) float64 {
	u, err := strconv.ParseUint(strings.TrimSpace(s), 16, 64)
	if err != nil {
		panic("invalid hex bits: " + s)
	}
	return math.Float64frombits(u)
}

func MakePatternBytes(n int64, seed int64) []byte {
	if n <= 0 {
		return []byte{}
	}
	out := make([]byte, n)
	st := uint32(seed) ^ 0x9e3779b9
	if st == 0 {
		st = 0x12345678
	}
	for i := int64(0); i < n; i++ {
		st ^= st << 13
		st ^= st >> 17
		st ^= st << 5
		out[i] = byte(st ^ uint32(i))
	}
	return out
}

func BytesSha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func MakeRepeatString(unit string, count int64) string {
	if count <= 0 {
		return ""
	}
	return strings.Repeat(unit, int(count))
}

func StringUtf8ByteLen(s string) int64 {
	return int64(len(s))
}

// Construct exact valid UTF-8 boundary scalar values around UTF-16 surrogates:
// U+0000 (NUL), U+007F, U+0080, U+07FF, U+0800, U+D7FF, U+E000, U+FFFD, U+FFFF, U+10000, U+1F419, U+10FFFF
func MakeSurrogateBoundaryStr() string {
	runes := []rune{
		0x0000, 0x007F, 0x0080, 0x07FF, 0x0800,
		0xD7FF, 0xE000, 0xFFFD, 0xFFFF,
		0x10000, 0x1F419, 0x10FFFF,
	}
	return string(runes)
}
