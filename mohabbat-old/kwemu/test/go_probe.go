package main

import (
	"fmt"
	"os"
	"runtime"
	"sync"
	"time"
)

func main() {
	var wg sync.WaitGroup
	ch := make(chan string, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			time.Sleep(5 * time.Millisecond)
			ch <- fmt.Sprintf("worker-%d", id)
		}(i)
	}
	wg.Wait()
	close(ch)
	entries, err := os.ReadDir(".")
	fmt.Printf("go=%s os=%s/%s dirs=%d err=%v", runtime.Version(), runtime.GOOS, runtime.GOARCH, len(entries), err)
	for msg := range ch {
		fmt.Printf(" %s", msg)
	}
	fmt.Println()
}
