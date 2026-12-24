package main

// Matter bridge status for the web app. The bridge itself is a separate
// process (matter/, Node.js); it serves its pairing details on a loopback
// status endpoint, and zuliserver passes them on at GET /api/matter so the
// web app can show the Google Home pairing code.

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"time"
)

// matterStatus is the GET /api/matter document.
type matterStatus struct {
	Enabled      bool   `json:"enabled"` // the bridge answered
	Name         string `json:"name,omitempty"`
	Commissioned bool   `json:"commissioned"`
	Fabrics      int    `json:"fabrics"`               // controllers commissioned
	ManualCode   string `json:"manual_code,omitempty"` // "1234-567-8901"
	QRPayload    string `json:"qr_payload,omitempty"`  // "MT:..."
	Plugs        int    `json:"plugs"`
	VendorID     int    `json:"vendor_id,omitempty"`
	ProductID    int    `json:"product_id,omitempty"`
	Error        string `json:"error,omitempty"` // why the bridge is unavailable
}

// matterClient reads the bridge's status endpoint; a nil client is disabled.
type matterClient struct {
	url  string
	http *http.Client
}

func newMatterClient(url string) *matterClient {
	if url == "" || url == "off" {
		return nil
	}
	return &matterClient{url: url, http: &http.Client{Timeout: 2 * time.Second}}
}

func (m *matterClient) status(ctx context.Context) matterStatus {
	if m == nil {
		return matterStatus{Error: "disabled (-matter-status is off)"}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, m.url, nil)
	if err != nil {
		return matterStatus{Error: err.Error()}
	}
	res, err := m.http.Do(req)
	if err != nil {
		return matterStatus{Error: "Matter bridge not running"}
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return matterStatus{Error: fmt.Sprintf("Matter bridge status: %s", res.Status)}
	}
	var st matterStatus
	if err := json.NewDecoder(res.Body).Decode(&st); err != nil {
		return matterStatus{Error: fmt.Sprintf("Matter bridge status: %v", err)}
	}
	st.Enabled, st.Error = true, ""
	return st
}

func (s *server) handleMatter(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.matter.status(r.Context()))
}

func (s *server) handleMatterQR(w http.ResponseWriter, r *http.Request) error {
	st := s.matter.status(r.Context())
	if !st.Enabled || st.QRPayload == "" {
		msg := st.Error
		if msg == "" {
			msg = "Matter bridge has no QR payload"
		}
		return &apiErr{status: http.StatusNotFound, msg: msg}
	}
	svg, err := qrSVG(st.QRPayload)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "image/svg+xml")
	w.Header().Set("Cache-Control", "no-store")
	_, err = w.Write(svg)
	return err
}
