package workerpid

import "os"

func GetPid() int64 {
	return int64(os.Getpid())
}
