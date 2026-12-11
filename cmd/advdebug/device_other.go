//go:build !darwin && !linux

package main

import (
	"errors"

	"github.com/go-ble/ble"
)

func newDevice() (ble.Device, error) {
	return nil, errors.New("advdebug: no BLE backend for this platform")
}
