package chaosops

import (
	"os"
	"time"
)

func GetPid() int64 {
	return int64(os.Getpid())
}

func SleepMs(ms int64) {
	if ms > 0 {
		time.Sleep(time.Duration(ms) * time.Millisecond)
	}
}

func SleepUs(us int64) {
	if us > 0 {
		time.Sleep(time.Duration(us) * time.Microsecond)
	}
}
