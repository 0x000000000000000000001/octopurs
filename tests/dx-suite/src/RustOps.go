package rustops

func XorAndChecksum(mask int64, data *Bytes) int64 {
	m := byte(mask & 0xff)
	var acc int64
	if data != nil {
		for _, b := range data.Data {
			acc = (acc + int64(b^m)) & 0x7fffffff
		}
	}
	return acc
}

func ReverseAndChecksum(data *Bytes) int64 {
	var acc int64
	if data != nil {
		n := len(data.Data)
		for i := 0; i < n; i++ {
			b := data.Data[n-1-i]
			acc = (acc + int64(b)*int64((i%7)+1)) & 0x7fffffff
		}
	}
	return acc
}
