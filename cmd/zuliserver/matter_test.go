package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestMatterStatus(t *testing.T) {
	bridge := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"name":"Zuli Bridge","commissioned":false,"fabrics":0,"manual_code":"1372-771-7515","qr_payload":"MT:Y.K904QI14Y6-451N00","plugs":3,"vendor_id":65521,"product_id":32768}`))
	}))
	defer bridge.Close()
	s := &server{matter: newMatterClient(bridge.URL)}

	rec := httptest.NewRecorder()
	s.handleMatter(rec, httptest.NewRequest("GET", "/api/matter", nil))
	var st matterStatus
	if err := json.Unmarshal(rec.Body.Bytes(), &st); err != nil {
		t.Fatal(err)
	}
	if !st.Enabled || st.ManualCode != "1372-771-7515" || st.Plugs != 3 || st.VendorID != 0xFFF1 {
		t.Fatalf("status = %+v", st)
	}

	rec = httptest.NewRecorder()
	s.wrap(s.handleMatterQR)(rec, httptest.NewRequest("GET", "/api/matter/qr.svg", nil))
	if rec.Code != 200 || !strings.HasPrefix(rec.Body.String(), "<svg") {
		t.Fatalf("qr: %d %.40s", rec.Code, rec.Body.String())
	}
}

func TestMatterStatusDown(t *testing.T) {
	bridge := httptest.NewServer(http.NotFoundHandler())
	url := bridge.URL
	bridge.Close() // nothing listens any more
	for _, s := range []*server{{matter: newMatterClient(url)}, {matter: newMatterClient("off")}} {
		rec := httptest.NewRecorder()
		s.handleMatter(rec, httptest.NewRequest("GET", "/api/matter", nil))
		var st matterStatus
		_ = json.Unmarshal(rec.Body.Bytes(), &st)
		if st.Enabled || st.Error == "" {
			t.Fatalf("status = %+v", st)
		}
		rec = httptest.NewRecorder()
		s.wrap(s.handleMatterQR)(rec, httptest.NewRequest("GET", "/api/matter/qr.svg", nil))
		if rec.Code != http.StatusNotFound {
			t.Fatalf("qr code = %d", rec.Code)
		}
	}
}
