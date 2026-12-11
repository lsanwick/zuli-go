//go:build darwin

package zuli

import (
	"github.com/go-ble/ble"
	"github.com/go-ble/ble/darwin"
)

// newDevice creates the platform BLE device (CoreBluetooth on macOS).
func newDevice() (ble.Device, error) {
	return darwin.NewDevice()
}
