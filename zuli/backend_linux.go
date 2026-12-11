//go:build linux

package zuli

import (
	"github.com/go-ble/ble"
	"github.com/go-ble/ble/linux"
)

// newDevice creates the platform BLE device. The go-ble linux backend talks
// to the Bluetooth controller through a raw AF_BLUETOOTH HCI socket, so it
// needs CAP_NET_RAW/CAP_NET_ADMIN (root or setcap) and the adapter must not
// be held by bluetoothd.
func newDevice() (ble.Device, error) {
	return linux.NewDevice()
}
