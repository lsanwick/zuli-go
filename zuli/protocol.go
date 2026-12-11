// Package zuli is a Go client for Zuli Smartplug BLE devices, based on the
// reverse-engineered protocol documented in the project wiki:
// https://github.com/lsanwick/zuli-go/wiki/BLE%E2%80%90Protocol
package zuli

import (
	"encoding/binary"
	"fmt"

	"github.com/go-ble/ble"
)

// GATT identifiers observed on a Zuli Smartplug (serial prefix ZSP10100A...).
const (
	// AdvertisedName is the BLE advertised name of the device.
	AdvertisedName = "Zuli Smartplug"

	// ServiceID is the primary GATT service UUID.
	ServiceID = "aca2bce0-bb13-4e77-8160-18552daf06e1"

	// CommandPipeID is the command characteristic: write a request, then read
	// the response from the same characteristic.
	CommandPipeID = "ffffff03-bb13-4e77-8160-18552daf06e1"

	// StateCharID is the state characteristic (read-only status).
	StateCharID = "ffffff04-bb13-4e77-8160-18552daf06e1"

	// SerialCharID is the serial-number characteristic (plain ASCII read).
	SerialCharID = "ffffff09-bb13-4e77-8160-18552daf06e1"
)

// Binary UUIDs for go-ble.
var (
	ServiceUUID     = ble.MustParse(ServiceID)
	CommandPipeUUID = ble.MustParse(CommandPipeID)
	StateCharUUID   = ble.MustParse(StateCharID)
	SerialCharUUID  = ble.MustParse(SerialCharID)
)

// Opcodes on the command pipe (values from zcs.py).
const (
	CmdReset             byte = 0x02
	CmdVersionRead       byte = 0x06
	CmdFlagsRead         byte = 0x07
	CmdClockSet          byte = 0x08
	CmdClockGet          byte = 0x09
	CmdNetworkSet        byte = 0x0a // recognized by firmware (BAD_LENGTH on probes)
	CmdNetworkGet        byte = 0x0b // recognized by firmware (BAD_LENGTH on probes)
	CmdModeSet           byte = 0x10
	CmdModeGet           byte = 0x11
	CmdRead              byte = 0x14
	CmdAttributeSet      byte = 0x15
	CmdAttributeGet      byte = 0x16
	CmdOn                byte = 0x17
	CmdOff               byte = 0x18
	CmdPowerRead         byte = 0x20
	CmdScheduleInfo      byte = 0x30
	CmdScheduleGet       byte = 0x31
	CmdScheduleEnable    byte = 0x32 // silent on tested firmware; do not rely on it
	CmdScheduleAdd       byte = 0x33
	CmdScheduleRemove    byte = 0x34
	CmdScheduleRemoveAll byte = 0x35
)

// Mode values for CmdModeSet/CmdModeGet.
const (
	ModeAppliance byte = 0
	ModeDimmable  byte = 1
)

// Status is the second byte of every response.
type Status byte

// Status codes observed during probing.
const (
	StatusSuccess      Status = 0x00
	StatusConstraint   Status = 0x02 // attribute byte constraint violation
	StatusUnable       Status = 0x04
	StatusBusy         Status = 0x05
	StatusInvalidParam Status = 0x06
	StatusAlreadySet   Status = 0x09
	StatusUnknownOp    Status = 0x0c
	StatusNotFound     Status = 0x0e
	StatusBadLength    Status = 0x0f
)

func (s Status) String() string {
	switch s {
	case StatusSuccess:
		return "success"
	case StatusConstraint:
		return "constraint violation"
	case StatusUnable:
		return "unable"
	case StatusBusy:
		return "busy"
	case StatusInvalidParam:
		return "invalid parameter"
	case StatusAlreadySet:
		return "already set"
	case StatusUnknownOp:
		return "unknown opcode"
	case StatusNotFound:
		return "not found"
	case StatusBadLength:
		return "bad length"
	}
	return fmt.Sprintf("unknown status 0x%02x", byte(s))
}

// Error reports the status if it is not StatusSuccess.
func (s Status) Error() string {
	if s == StatusSuccess {
		return ""
	}
	return s.String()
}

// OnPacket builds the ON request. Brightness is clamped to 0..100.
// Brightness is ignored by the plug in appliance mode.
func OnPacket(brightness int) []byte {
	if brightness < 0 {
		brightness = 0
	}
	if brightness > 100 {
		brightness = 100
	}
	return []byte{CmdOn, 0, 0, 0, 0, byte(brightness), 0, 0, 0}
}

// OffPacket builds the OFF request (must be 4 bytes or the plug replies
// BAD_LENGTH).
func OffPacket() []byte {
	return []byte{CmdOff, 0, 0, 0}
}

// ReadPacket builds the READ request (current + configured brightness).
func ReadPacket() []byte {
	return []byte{CmdRead}
}

// BrightnessPacket builds the 0x19 brightness-read request.
func BrightnessPacket() []byte {
	return []byte{0x19}
}

// VersionPacket builds the VERSION READ request (two bytes: opcode + 0).
func VersionPacket() []byte {
	return []byte{CmdVersionRead, 0}
}

// ModeGetPacket builds the GET MODE request (opcode + padding zero).
func ModeGetPacket() []byte {
	return []byte{CmdModeGet, 0}
}

// ModeSetPacket builds a SET MODE request.
func ModeSetPacket(mode byte) []byte {
	return []byte{CmdModeSet, mode}
}

// Power is a decoded CmdPowerRead reading. Verified against a 5.3 W lamp:
// power scales with dim level; the plug's last payload byte is ADC noise.
type Power struct {
	CurrentMA  uint16 // RMS current, mA (big-endian u16, payload[0:2])
	PowerMW    uint32 // active power, mW (big-endian 24-bit, payload[2:5])
	PFMilli    uint16 // power factor x1000 (big-endian u16, payload[5:7])
	RawPayload []byte // full 10-byte payload
}

// ParsePower decodes a power-read response.
func ParsePower(resp []byte) (Power, error) {
	if len(resp) < 2 {
		return Power{}, fmt.Errorf("zuli: power response too short: %x", resp)
	}
	if Status(resp[1]) != StatusSuccess {
		return Power{}, fmt.Errorf("zuli: power read: %s", Status(resp[1]))
	}
	payload := resp[2:]
	if len(payload) < 7 {
		return Power{}, fmt.Errorf("zuli: power payload too short: %x", payload)
	}
	return Power{
		CurrentMA:  binary.BigEndian.Uint16(payload[0:2]),
		PowerMW:    uint32(payload[2])<<16 | uint32(payload[3])<<8 | uint32(payload[4]),
		PFMilli:    binary.BigEndian.Uint16(payload[5:7]),
		RawPayload: append([]byte(nil), payload...),
	}, nil
}

// ParseMode decodes a get-mode response; returns ModeAppliance or ModeDimmable.
func ParseMode(resp []byte) (byte, error) {
	if len(resp) < 3 {
		return 0, fmt.Errorf("zuli: mode response too short: %x", resp)
	}
	if Status(resp[1]) != StatusSuccess {
		return 0, fmt.Errorf("zuli: mode get: %s", Status(resp[1]))
	}
	return resp[2], nil
}
