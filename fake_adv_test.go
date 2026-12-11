package zuli

import "github.com/go-ble/ble"

// fakeAdv is a test double for ble.Advertisement, populated from real
// advertisement captures.
type fakeAdv struct {
	localName string
	mfg       []byte
	rssi      int
}

func (f fakeAdv) LocalName() string              { return f.localName }
func (f fakeAdv) ManufacturerData() []byte       { return f.mfg }
func (f fakeAdv) ServiceData() []ble.ServiceData { return nil }
func (f fakeAdv) Services() []ble.UUID           { return nil }
func (f fakeAdv) OverflowService() []ble.UUID    { return nil }
func (f fakeAdv) TxPowerLevel() int              { return 0 }
func (f fakeAdv) Connectable() bool              { return true }
func (f fakeAdv) SolicitedService() []ble.UUID   { return nil }
func (f fakeAdv) RSSI() int                      { return f.rssi }
func (f fakeAdv) Addr() ble.Addr                 { return ble.NewAddr("fake") }
