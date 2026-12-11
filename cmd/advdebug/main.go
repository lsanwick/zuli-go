// Debug: print every advertisement for 8 seconds, unfiltered.
package main

import (
	"context"
	"fmt"
	"time"

	"github.com/go-ble/ble"
	"github.com/go-ble/ble/darwin"
)

func main() {
	d, err := darwin.NewDevice()
	if err != nil {
		panic(err)
	}
	ble.SetDefaultDevice(d)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	n := 0
	err = ble.Scan(ctx, true, func(a ble.Advertisement) {
		n++
		fmt.Printf("[%d] name=%q addr=%v rssi=%d mfg=% x svc=%v\n",
			n, a.LocalName(), a.Addr(), a.RSSI(), a.ManufacturerData(), a.Services())
	}, nil)
	fmt.Println("scan done:", err)
}
