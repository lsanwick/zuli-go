// Schedule wire format and device access (docs/protocol.md §4 "Schedules").
package zuli

import (
	"context"
	"fmt"
)

// Schedule actions.
const (
	ActionOn  byte = 0x01
	ActionOff byte = 0x02
)

// ScheduleRecord is the on-wire schedule record (10 bytes):
//
//	[id=00, action, 00, 00, hh, mm, ss, weekdays, enabled, 00]
//
// weekdays is a Sunday-first bitmask (bit 0 = Sunday); 0x7f = every day.
// The device assigns the trailing schedule-id byte; apps should treat the
// whole record content (minus id/schedule-id) as the identity.
type ScheduleRecord struct {
	Action     byte // ActionOn or ActionOff
	Hour       byte
	Minute     byte
	Second     byte
	Weekdays   byte // Sunday-first bitmask
	Enabled    bool
	ScheduleID byte // assigned by the device; informational
}

// Marshal renders the record in wire order. The leading id byte is always 0
// for adds; the trailing byte carries the device-assigned id.
func (r ScheduleRecord) Marshal() []byte {
	e := byte(0)
	if r.Enabled {
		e = 1
	}
	return []byte{0, r.Action, 0, 0, r.Hour, r.Minute, r.Second, r.Weekdays, e, r.ScheduleID}
}

// ParseScheduleRecord decodes a 10-byte wire record.
func ParseScheduleRecord(raw []byte) (ScheduleRecord, error) {
	if len(raw) < 10 {
		return ScheduleRecord{}, fmt.Errorf("zuli: schedule record too short: %x", raw)
	}
	return ScheduleRecord{
		Action:     raw[1],
		Hour:       raw[4],
		Minute:     raw[5],
		Second:     raw[6],
		Weekdays:   raw[7],
		Enabled:    raw[8] == 1,
		ScheduleID: raw[9],
	}, nil
}

// Key returns the content identity of a record, excluding device-assigned
// identifiers. Two records with the same Key describe the same schedule.
func (r ScheduleRecord) Key() string {
	return fmt.Sprintf("%02x-%02x:%02x:%02x-%02x-%v",
		r.Action, r.Hour, r.Minute, r.Second, r.Weekdays, r.Enabled)
}

// WeekdayBits converts a Monday-first [7]bool (index 0 = Monday, as in
// zcs.py and Go's time ordering adapted) into the device's Sunday-first
// bitmask.
func WeekdayBits(mondayFirst [7]bool) byte {
	var bits byte
	for i, ok := range mondayFirst {
		if !ok {
			continue
		}
		// zcs.py: shift = (i + 1) % 7 with i Monday-first.
		bits |= 1 << uint((i+1)%7)
	}
	return bits
}

// WeekdaysMonday converts a Sunday-first bitmask back to Monday-first
// [7]bool.
func (r ScheduleRecord) WeekdaysMonday() [7]bool {
	var out [7]bool
	for i := range out {
		out[i] = r.Weekdays&byte(1<<uint((i+1)%7)) != 0
	}
	return out
}

// ScheduleAddPacket builds the schedule-add request: opcode + the full
// 10-byte record (its leading id byte is 0 for adds — there is no separate
// parameter byte; an extra byte is rejected with BAD_LENGTH).
func ScheduleAddPacket(r ScheduleRecord) []byte {
	p := []byte{CmdScheduleAdd}
	return append(p, r.Marshal()...)
}

// ScheduleGetPacket builds a schedule-get request. Index is 1-based.
func ScheduleGetPacket(index byte) []byte {
	return []byte{CmdScheduleGet, index}
}

// ScheduleRemovePacket builds the schedule-remove request: 34 00 + the
// record's content bytes (action through weekdays). Matches by content, not
// index; a leading id byte other than 0 is rejected by the device.
func ScheduleRemovePacket(r ScheduleRecord) []byte {
	return []byte{CmdScheduleRemove, 0, r.Action, 0, 0, r.Hour, r.Minute, r.Second, r.Weekdays}
}

// ScheduleRemoveAllPacket builds the remove-all request with its confirmation
// magic (0xb43c big-endian).
func ScheduleRemoveAllPacket() []byte {
	return []byte{CmdScheduleRemoveAll, 0xb4, 0x3c}
}

// ScheduleInfoPacket builds the schedule-info request.
func ScheduleInfoPacket() []byte {
	return []byte{CmdScheduleInfo, 0}
}

// ScheduleInfo is the decoded 0x30 response: count of stored schedules,
// maximum capacity, generation byte and an opaque content hash tail.
type ScheduleInfo struct {
	Count byte
	Max   byte
	Gen   byte
	Tail  [2]byte
}

// ParseScheduleInfo decodes a schedule-info response.
func ParseScheduleInfo(resp []byte) (ScheduleInfo, error) {
	if err := checkStatus(resp, "schedule info"); err != nil {
		return ScheduleInfo{}, err
	}
	if len(resp) < 7 {
		return ScheduleInfo{}, fmt.Errorf("zuli: schedule info too short: %x", resp)
	}
	return ScheduleInfo{
		Count: resp[2],
		Max:   resp[3],
		Gen:   resp[4],
		Tail:  [2]byte{resp[5], resp[6]},
	}, nil
}

// ScheduleInfo reads schedule count/capacity/generation from the device.
func (z *Device) ScheduleInfo(ctx context.Context) (ScheduleInfo, error) {
	resp, err := z.Command(ScheduleInfoPacket())
	if err != nil {
		return ScheduleInfo{}, err
	}
	return ParseScheduleInfo(resp)
}

// Schedules reads all schedules currently stored on the device. Indices are
// 1-based; the device returns INVALID_PARAM past the last record.
func (z *Device) Schedules(ctx context.Context) ([]ScheduleRecord, error) {
	info, err := z.ScheduleInfo(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]ScheduleRecord, 0, info.Count)
	for i := byte(1); i <= info.Count; i++ {
		resp, err := z.Command(ScheduleGetPacket(i))
		if err != nil {
			return nil, err
		}
		if st, _ := ParseStatus(resp); st != StatusSuccess {
			return nil, fmt.Errorf("zuli: schedule get %d: %s", i, st)
		}
		if len(resp) < 12 {
			return nil, fmt.Errorf("zuli: schedule get %d: short response: %x", i, resp)
		}
		rec, err := ParseScheduleRecord(resp[2:])
		if err != nil {
			return nil, fmt.Errorf("zuli: schedule get %d: %w", i, err)
		}
		out = append(out, rec)
	}
	return out, nil
}

// AddSchedule stores one schedule on the device.
func (z *Device) AddSchedule(ctx context.Context, r ScheduleRecord) error {
	resp, err := z.Command(ScheduleAddPacket(r))
	if err != nil {
		return err
	}
	return checkStatus(resp, "schedule add")
}

// RemoveSchedule deletes the schedule matching r's content. Returns an
// error wrapping StatusNotFound when no record matches.
func (z *Device) RemoveSchedule(ctx context.Context, r ScheduleRecord) error {
	resp, err := z.Command(ScheduleRemovePacket(r))
	if err != nil {
		return err
	}
	return checkStatus(resp, "schedule remove")
}

// RemoveAllSchedules deletes every schedule on the device.
func (z *Device) RemoveAllSchedules(ctx context.Context) error {
	resp, err := z.Command(ScheduleRemoveAllPacket())
	if err != nil {
		return err
	}
	return checkStatus(resp, "schedule remove all")
}
