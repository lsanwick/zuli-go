//go:build linux

package zuli

import (
	"sync"

	"github.com/go-ble/ble"
	"github.com/go-ble/ble/linux"
)

// The go-ble linux backend talks to the Bluetooth controller through a raw
// AF_BLUETOOTH HCI user channel, which is exclusive: the kernel only allows
// one such socket per adapter, and HCIDEVDOWN fails with EBUSY while another
// channel is bound. It also needs CAP_NET_RAW/CAP_NET_ADMIN (root or setcap)
// and the adapter must not be held by bluetoothd.
//
// Because of the exclusivity, the linux backend hands out a single shared
// device per process; every Scan/ScanAll/Connect reuses it instead of opening
// a second HCI socket.
var (
	sharedDevM sync.Mutex
	sharedDev  ble.Device
)

func newDevice() (ble.Device, error) {
	sharedDevM.Lock()
	defer sharedDevM.Unlock()
	if sharedDev != nil {
		return sharedDev, nil
	}
	d, err := linux.NewDevice()
	if err != nil {
		return nil, err
	}
	sharedDev = d
	return d, nil
}
