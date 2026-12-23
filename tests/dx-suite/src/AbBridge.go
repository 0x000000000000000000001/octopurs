package abbridge

func MkArrayBuffer(s string) []byte {
	return []byte(s)
}

func ArrayBufferByteLen(ab []byte) int64 {
	return int64(len(ab))
}
