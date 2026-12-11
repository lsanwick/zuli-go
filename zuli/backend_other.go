//go:build !darwin && !linux

package zuli

import (
	"errors"

	"github.com/go-ble/ble"
)

// newDevice: go-ble only provides darwin (CoreBluetooth) and linux (raw HCI
// socket) backends.
func newDevice() (ble.Device, error) {
	return nil, errors.New("zuli: no BLE backend for this platform")
}
