// zuliscan lists every Zuli plug visible in one scan window.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/lsanwick/zuli-go/zuli"
)

func main() {
	window := flag.Duration("window", 8*time.Second, "scan window length")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), *window+5*time.Second)
	defer cancel()
	devs, err := zuli.ScanAll(ctx, &zuli.ScanOptions{Timeout: *window})
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
	if len(devs) == 0 {
		fmt.Println("no plugs found (the plug only advertises while disconnected)")
		return
	}
	for _, d := range devs {
		ad := d.Advert
		fmt.Printf("%s rssi=%d", d.Addr, ad.RSSI)
		if ad.Available {
			fmt.Printf(" brightness=%d", ad.Brightness)
		}
		fmt.Printf(" raw=% x\n", ad.Raw)
	}
}
