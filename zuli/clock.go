// Clock sync and attribute access (docs/protocol.md §4 "Clock"/"Attributes").
package zuli

import (
	"context"
	"fmt"
	"time"
)

// ClockTime is the device clock. Weekday follows the official app formula
// (Sunday = 1 … Saturday = 7), not Go's time.Weekday ordering.
type ClockTime struct {
	Year    uint16 // big-endian u16 on the wire
	Month   byte
	Day     byte
	Weekday byte // Sunday = 1 … Saturday = 7
	Hour    byte
	Minute  byte
	Second  byte
}

// ClockFromTime converts a local time.Time to the device clock encoding.
func ClockFromTime(t time.Time) ClockTime {
	return ClockTime{
		Year:    uint16(t.Year()),
		Month:   byte(t.Month()),
		Day:     byte(t.Day()),
		Weekday: byte(t.Weekday()) + 1, // Go: Sunday=0 → wire Sunday=1
		Hour:    byte(t.Hour()),
		Minute:  byte(t.Minute()),
		Second:  byte(t.Second()),
	}
}

// Time converts back to time.Time (location local to the plug, which has no
// timezone awareness).
func (c ClockTime) Time() time.Time {
	return time.Date(int(c.Year), time.Month(c.Month), int(c.Day),
		int(c.Hour), int(c.Minute), int(c.Second), 0, time.Local)
}

// Marshal renders the 8 wire bytes: [yr_hi yr_lo mo day weekday hh mm ss].
func (c ClockTime) Marshal() []byte {
	return []byte{byte(c.Year >> 8), byte(c.Year), c.Month, c.Day,
		c.Weekday, c.Hour, c.Minute, c.Second}
}

// ParseClock decodes an 0x09 clock response payload (8 bytes).
func ParseClock(payload []byte) (ClockTime, error) {
	if len(payload) < 8 {
		return ClockTime{}, fmt.Errorf("zuli: clock payload too short: %x", payload)
	}
	return ClockTime{
		Year:    uint16(payload[0])<<8 | uint16(payload[1]),
		Month:   payload[2],
		Day:     payload[3],
		Weekday: payload[4],
		Hour:    payload[5],
		Minute:  payload[6],
		Second:  payload[7],
	}, nil
}

// ClockSetPacket builds the clock-set request.
func ClockSetPacket(c ClockTime) []byte {
	p := []byte{CmdClockSet}
	return append(p, c.Marshal()...)
}

// ClockGetPacket builds the clock-get request.
func ClockGetPacket() []byte {
	return []byte{CmdClockGet}
}

// Clock reads the device clock. The plug has no timezone; it keeps whatever
// it was last set to (or the factory default 2015-06-22 when unset).
func (z *Device) Clock(ctx context.Context) (ClockTime, error) {
	resp, err := z.Command(ClockGetPacket())
	if err != nil {
		return ClockTime{}, err
	}
	if err := checkStatus(resp, "clock get"); err != nil {
		return ClockTime{}, err
	}
	return ParseClock(resp[2:])
}

// SetClock writes the device clock.
func (z *Device) SetClock(ctx context.Context, c ClockTime) error {
	resp, err := z.Command(ClockSetPacket(c))
	if err != nil {
		return err
	}
	return checkStatus(resp, "clock set")
}

// AttrGetPacket builds the attribute-get request.
func AttrGetPacket() []byte {
	return []byte{CmdAttributeGet}
}

// AttrSetPacket builds the attribute-set request from a 7-byte payload.
// Byte 0 = configured brightness (verified); bytes 1–6 must keep their
// observed constant 80 00 fa 80 00 fa — the device rejects other values
// with a constraint violation, and other lengths with BAD_LENGTH.
func AttrSetPacket(payload []byte) []byte {
	p := []byte{CmdAttributeSet}
	return append(p, payload...)
}

// Attributes reads the 7-byte attribute payload (0x16).
func (z *Device) Attributes(ctx context.Context) ([]byte, error) {
	resp, err := z.Command(AttrGetPacket())
	if err != nil {
		return nil, err
	}
	if err := checkStatus(resp, "attribute get"); err != nil {
		return nil, err
	}
	if len(resp) < 9 {
		return nil, fmt.Errorf("zuli: attribute payload too short: %x", resp)
	}
	return append([]byte(nil), resp[2:9]...), nil
}

// ConfiguredBrightness returns the "set" brightness (payload byte 0 of the
// attribute record — the value a plain ON uses).
func (z *Device) ConfiguredBrightness(ctx context.Context) (int, error) {
	attrs, err := z.Attributes(ctx)
	if err != nil {
		return 0, err
	}
	return int(attrs[0]), nil
}

// SetConfiguredBrightness sets the configured brightness, preserving the
// constant tail bytes the firmware requires.
func (z *Device) SetConfiguredBrightness(ctx context.Context, brightness int) error {
	if brightness < 0 || brightness > 100 {
		return fmt.Errorf("zuli: brightness %d out of range", brightness)
	}
	attrs, err := z.Attributes(ctx)
	if err != nil {
		return err
	}
	attrs[0] = byte(brightness)
	resp, err := z.Command(AttrSetPacket(attrs))
	if err != nil {
		return err
	}
	return checkStatus(resp, "attribute set")
}
