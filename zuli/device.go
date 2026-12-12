// Package zuli: BLE device session — connect, exchange commands, read state.
package zuli

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/go-ble/ble"
)

const zuliCompanyID uint16 = 0x0195

// Device wraps a connected Zuli Smartplug.
type Device struct {
	client ble.Client
	// lastAdv holds the advertisement captured at connect time.
	lastAdv AdvertData
	cmdPipe *ble.Characteristic
	state   *ble.Characteristic
	serial  *ble.Characteristic
}

// AdvertData is data decoded from the manufacturer advertisement.
type AdvertData struct {
	Name       string
	Brightness int // 0..100; 0 means off. Only valid when Available.
	Available  bool
	RSSI       int
	Raw        []byte // full manufacturer data incl. company-ID bytes
}

// ScanOptions tunes discovery.
type ScanOptions struct {
	Timeout time.Duration // default 10s
	// TargetAddr restricts discovery to one BLE address. When empty, Scan
	// returns the first Zuli advertisement found — which may be a different
	// plug than intended when several are in range.
	TargetAddr string
}

// isZuli is the default scan filter: match the advertised name.
func isZuli(a ble.Advertisement) bool {
	return a.LocalName() == AdvertisedName
}

// newDevice is implemented per platform in backend_darwin.go /
// backend_linux.go / backend_other.go.

// Scan finds one Zuli Smartplug advertisement.
// Note: ble.Find returns the deadline error even when it collected matches,
// so we run our own scan loop and stop at the first hit.
func Scan(ctx context.Context, opts *ScanOptions) (ble.Advertisement, error) {
	if opts == nil || opts.Timeout == 0 {
		opts = &ScanOptions{Timeout: 10 * time.Second}
	}
	d, err := newDevice()
	if err != nil {
		return nil, fmt.Errorf("zuli: bluetooth init: %w", err)
	}
	ble.SetDefaultDevice(d)
	sctx, cancel := context.WithTimeout(ctx, opts.Timeout)
	defer cancel()
	found := make(chan ble.Advertisement, 1)
	done := make(chan struct{})
	scanCtx, stop := context.WithCancel(sctx)
	defer func() { stop(); <-done }()
	go func() {
		defer close(done)
		_ = ble.Scan(scanCtx, false, func(a ble.Advertisement) {
			if isZuli(a) && (opts.TargetAddr == "" || a.Addr().String() == opts.TargetAddr) {
				select {
				case found <- a:
					stop()
				default:
				}
			}
		}, nil)
	}()
	select {
	case a := <-found:
		return a, nil
	case <-sctx.Done():
		if opts.TargetAddr != "" {
			return nil, fmt.Errorf("zuli: no %q at %s found in %s", AdvertisedName, opts.TargetAddr, opts.Timeout)
		}
		return nil, fmt.Errorf("zuli: no %q found in %s", AdvertisedName, opts.Timeout)
	}
}

// Connect scans for a Zuli Smartplug and connects to it.
// Note: we deliberately avoid ble.Connect here — on the darwin backend its
// scan handler deadlocks against Dial (unbuffered advertisement channel).
func Connect(ctx context.Context, opts *ScanOptions) (*Device, error) {
	adv, err := Scan(ctx, opts)
	if err != nil {
		return nil, err
	}
	// On linux this returns the same shared device Scan already used (one
	// exclusive HCI socket per process); on darwin it creates a fresh one.
	d, err := newDevice()
	if err != nil {
		return nil, fmt.Errorf("zuli: bluetooth init: %w", err)
	}
	ble.SetDefaultDevice(d)
	z := &Device{}
	z.lastAdv = DecodeAdvertisement(adv)

	// The link can drop right after the connection is established, during
	// GATT profile discovery (observed intermittently on the linux HCI
	// backend). Retry the whole dial+discover step a few times before
	// giving up; a fresh scan is only needed if every attempt fails.
	var profile *ble.Profile
	var client ble.Client
	var profileErr error
	for attempt := 1; attempt <= 3; attempt++ {
		cctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		var derr error
		client, derr = ble.Dial(cctx, adv.Addr())
		cancel()
		if derr != nil {
			profileErr = derr
			client = nil
			time.Sleep(300 * time.Millisecond)
			continue
		}
		profile, profileErr = client.DiscoverProfile(true)
		if profileErr == nil {
			break
		}
		client.CancelConnection()
		client = nil
		profile = nil
		time.Sleep(300 * time.Millisecond)
	}
	if client == nil || profile == nil {
		return nil, fmt.Errorf("zuli: connect: failed after retries: %w", profileErr)
	}
	z.client = client

	// Bind known characteristics.
	for _, svc := range profile.Services {
		chars, err := client.DiscoverCharacteristics(nil, svc)
		if err != nil {
			continue
		}
		for _, c := range chars {
			switch {
			case c.UUID.Equal(CommandPipeUUID):
				z.cmdPipe = c
			case c.UUID.Equal(StateCharUUID):
				z.state = c
			case c.UUID.Equal(SerialCharUUID):
				z.serial = c
			}
		}
	}
	if z.cmdPipe == nil {
		client.CancelConnection()
		return nil, fmt.Errorf("zuli: command pipe %s not found on device", CommandPipeID)
	}
	return z, nil
}

// Disconnect closes the BLE connection.
func (z *Device) Disconnect() error {
	if z.client == nil {
		return nil
	}
	return z.client.CancelConnection()
}

// Alive returns a channel that is closed when the underlying BLE connection
// is lost, so callers can watch link liveness without polling. Available on
// every go-ble backend.
func (z *Device) Alive() <-chan struct{} { return z.client.Disconnected() }

// LastAdvertisement returns the advertisement captured at connect time.
func (z *Device) LastAdvertisement() AdvertData { return z.lastAdv }

// Serial returns the device serial number (plain GATT read on ffffff09),
// e.g. "ZSP10100A15102640272". Used to key stored desired state.
func (z *Device) Serial(ctx context.Context) (string, error) {
	if z.serial == nil {
		return "", fmt.Errorf("zuli: serial characteristic not found")
	}
	raw, err := z.client.ReadCharacteristic(z.serial)
	if err != nil {
		return "", fmt.Errorf("zuli: serial read: %w", err)
	}
	return strings.TrimSpace(string(raw)), nil
}

// Command exchanges one request/response pair on the command pipe.
// Request: [opcode, payload...]. Response: [opcode, status, payload...].
func (z *Device) Command(req []byte) ([]byte, error) {
	if len(req) == 0 {
		return nil, fmt.Errorf("zuli: empty request")
	}
	if err := z.client.WriteCharacteristic(z.cmdPipe, req, false); err != nil {
		return nil, fmt.Errorf("zuli: write %x: %w", req, err)
	}
	// The plug processes the command asynchronously and fills the pipe
	// value afterwards, so an immediate read can come back empty (observed
	// on the linux HCI backend; probe/probe_deep.py notes the same delay).
	// Poll briefly until the response is populated.
	deadline := time.Now().Add(2 * time.Second)
	for {
		resp, err := z.client.ReadCharacteristic(z.cmdPipe)
		if err != nil {
			return nil, fmt.Errorf("zuli: read: %w", err)
		}
		if len(resp) >= 2 || !time.Now().Before(deadline) {
			return resp, nil
		}
		time.Sleep(25 * time.Millisecond)
	}
}

// checkStatus returns an error if the response status is not success.
func checkStatus(resp []byte, what string) error {
	st, err := ParseStatus(resp)
	if err != nil {
		return err
	}
	if st != StatusSuccess {
		return fmt.Errorf("zuli: %s: %s", what, st)
	}
	return nil
}

// ParseStatus extracts the status byte from a response.
func ParseStatus(resp []byte) (Status, error) {
	if len(resp) < 2 {
		return 0, fmt.Errorf("zuli: response too short: %x", resp)
	}
	return Status(resp[1]), nil
}

// Version reads the firmware version. The payload is raw version bytes
// (e.g. 01 00 09 05 00 05 64), formatted like zcs.py: firmware.major.minus...,
// hardware, other.
func (z *Device) Version(ctx context.Context) (string, error) {
	resp, err := z.Command(VersionPacket())
	if err != nil {
		return "", err
	}
	if err := checkStatus(resp, "version read"); err != nil {
		return "", err
	}
	if len(resp) < 3 {
		return "", fmt.Errorf("zuli: version payload missing: %x", resp)
	}
	parts := resp[2:]
	strs := make([]string, len(parts))
	for i, b := range parts {
		strs[i] = strconv.Itoa(int(b))
	}
	switch len(parts) {
	case 3, 4:
		return strings.Join(strs, "."), nil
	case 7:
		return fmt.Sprintf("%s (HW: %s.%s, Other: %s)",
			strings.Join(strs[:4], "."), strs[4], strs[5], strs[6]), nil
	}
	return strings.Join(strs, "."), nil
}

// Mode gets the current operating mode.
func (z *Device) Mode(ctx context.Context) (byte, error) {
	resp, err := z.Command(ModeGetPacket())
	if err != nil {
		return 0, err
	}
	return ParseMode(resp)
}

// SetMode sets the operating mode (appliance or dimmable).
func (z *Device) SetMode(ctx context.Context, mode byte) error {
	resp, err := z.Command(ModeSetPacket(mode))
	if err != nil {
		return err
	}
	return checkStatus(resp, "set mode")
}

// On turns the plug on at a brightness (0..100; ignored in appliance mode).
func (z *Device) On(ctx context.Context, brightness int) error {
	resp, err := z.Command(OnPacket(brightness))
	if err != nil {
		return err
	}
	return checkStatus(resp, "on")
}

// Off turns the plug off.
func (z *Device) Off(ctx context.Context) error {
	resp, err := z.Command(OffPacket())
	if err != nil {
		return err
	}
	return checkStatus(resp, "off")
}

// Read gets the current on/off + brightness via cmd 0x14.
// Response: 14 00 [cur] [set] 80 00 fa 80 00 fa — cur = current brightness
// (0 = off), set = configured brightness.
func (z *Device) Read(ctx context.Context) (on bool, brightness int, err error) {
	resp, err := z.Command(ReadPacket())
	if err != nil {
		return false, 0, err
	}
	if err := checkStatus(resp, "read"); err != nil {
		return false, 0, err
	}
	if len(resp) < 4 {
		return false, 0, fmt.Errorf("zuli: read response too short: %x", resp)
	}
	brightness = int(resp[2])
	return brightness != 0, brightness, nil
}

// Power reads the power-meter snapshot.
func (z *Device) Power(ctx context.Context) (Power, error) {
	resp, err := z.Command([]byte{CmdPowerRead})
	if err != nil {
		return Power{}, err
	}
	return ParsePower(resp)
}

// DecodeAdvertisement decodes manufacturer data from an advertisement.
// Payload layout (after the 2-byte company ID): 8c ee [brightness] 00 00 02
// (docs/protocol.md §1).
func DecodeAdvertisement(a ble.Advertisement) AdvertData {
	d := AdvertData{Name: a.LocalName(), RSSI: a.RSSI()}
	mfg := a.ManufacturerData()
	d.Raw = mfg
	// CoreBluetooth reports the company ID as the first two bytes, little
	// endian; the Linux (raw HCI) backend may differ. Accept both byte
	// orders plus bare payloads.
	payload := mfg
	if len(mfg) >= 2 && uint16(mfg[0])|uint16(mfg[1])<<8 == zuliCompanyID {
		payload = mfg[2:]
	} else if len(mfg) >= 4 {
		// Try big-endian company ID too.
		if uint16(mfg[0])<<8|uint16(mfg[1]) == zuliCompanyID {
			payload = mfg[2:]
		}
	}
	if len(payload) >= 6 && payload[0] == 0x8c && payload[1] == 0xee {
		d.Available = true
		d.Brightness = int(payload[2])
	}
	return d
}
