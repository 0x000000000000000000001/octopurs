package rustops

func XorAndChecksum(mask int64, data []byte) int64 {
	m := byte(mask & 0xff)
	var acc int64
	for _, b := range data {
		acc = (acc + int64(b^m)) & 0x7fffffff
	}
	return acc
}

func ReverseAndChecksum(data []byte) int64 {
	var acc int64
	n := len(data)
	for i := 0; i < n; i++ {
		b := data[n-1-i]
		acc = (acc + int64(b)*int64((i%7)+1)) & 0x7fffffff
	}
	return acc
}
