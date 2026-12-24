// zuliserver: HTTP server exposing the Zuli BLE hub to the web UI.
//
// It serves the REST API described in api/openapi.yaml plus the built React
// frontend (embedded when present). Designed to run always-on so phones on
// the LAN (or via Tailscale) can control the plugs through it.
package main

import (
	"context"
	"embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/lsanwick/zuli-go/internal/hub"
	"github.com/lsanwick/zuli-go/zuli"
)

//go:embed all:webui
var webFS embed.FS

func main() {
	addr := flag.String("addr", ":8737", "listen address")
	dir := flag.String("dir", "", "state directory (default $ZULI_STATE_DIR or platform config dir)")
	noAuto := flag.Bool("no-auto", false, "start with auto mode off (no unattended scan/connect/sync)")
	homekit := flag.Bool("homekit", false, "publish the plugs to Apple HomeKit as a bridge (pairing state in <state dir>/homekit)")
	homekitAddr := flag.String("homekit-addr", ":51826", "HomeKit (HAP) listen address")
	homekitPin := flag.String("homekit-pin", "", "HomeKit setup code, 8 digits (default: random, stored in the state dir)")
	homekitName := flag.String("homekit-name", "Zuli Bridge", "HomeKit bridge name")
	matterStatusURL := flag.String("matter-status", "http://127.0.0.1:5542/status", "status URL of the Matter bridge (matter/), shown in the web app; \"off\" to disable")
	flag.Parse()

	stateDir, err := resolveDir(*dir)
	if err != nil {
		log.Fatal(err)
	}
	reg, err := zuli.OpenRegistry(stateDir)
	if err != nil {
		log.Fatal(err)
	}
	store, err := zuli.NewFileStore(stateDir)
	if err != nil {
		log.Fatal(err)
	}
	groups, err := hub.OpenGroupStore(stateDir)
	if err != nil {
		log.Fatal(err)
	}

	h := hub.New(reg, store, groups)
	if *noAuto {
		h.SetAuto(false)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	h.Run(ctx)
	srv := &server{hub: h, matter: newMatterClient(*matterStatusURL)}
	if *homekit {
		var err error
		srv.hk, err = startHomeKit(ctx, h, homeKitConfig{
			stateDir: stateDir,
			addr:     *homekitAddr,
			pin:      *homekitPin,
			name:     *homekitName,
		})
		if err != nil {
			log.Fatal(err)
		}
	}

	mux := http.NewServeMux()
	srv.routes(mux)

	httpSrv := &http.Server{
		Addr:              *addr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		<-ctx.Done()
		shctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shctx)
	}()

	fmt.Printf("zuliserver: state dir %s, listening on %s\n", reg.Path(), *addr)
	if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}

type server struct {
	hub    *hub.Hub
	hk     *homeKit      // nil unless -homekit
	matter *matterClient // nil when -matter-status is off
}

func (s *server) routes(mux *http.ServeMux) {
	// API
	mux.HandleFunc("GET /api/state", s.handleState)
	mux.HandleFunc("GET /api/events", s.handleEvents)
	mux.HandleFunc("POST /api/plugs/{key}/connect", s.wrap(s.handleConnect))
	mux.HandleFunc("POST /api/plugs/{key}/disconnect", s.wrap(s.handleDisconnect))
	mux.HandleFunc("POST /api/plugs/{key}/on", s.wrap(s.handleOn))
	mux.HandleFunc("POST /api/plugs/{key}/off", s.wrap(s.handleOff))
	mux.HandleFunc("POST /api/plugs/{key}/power", s.wrap(s.handlePlugPower))
	mux.HandleFunc("POST /api/plugs/{key}/refresh", s.wrap(s.handleRefresh))
	mux.HandleFunc("GET /api/plugs/{key}/device-schedules", s.wrap(s.handleDeviceSchedules))
	mux.HandleFunc("GET /api/plugs/{key}/desired", s.wrap(s.handleGetDesired))
	mux.HandleFunc("PUT /api/plugs/{key}/desired", s.wrap(s.handlePutDesired))
	mux.HandleFunc("POST /api/plugs/{key}/sync", s.wrap(s.handleSync))
	mux.HandleFunc("PUT /api/plugs/{key}/name", s.wrap(s.handleRename))
	mux.HandleFunc("PUT /api/plugs/{key}/group", s.wrap(s.handleSetPlugGroup))
	mux.HandleFunc("PUT /api/auto", s.wrap(s.handleSetAuto))
	mux.HandleFunc("GET /api/homekit", s.handleHomeKit)
	mux.HandleFunc("GET /api/homekit/qr.svg", s.wrap(s.handleHomeKitQR))
	mux.HandleFunc("GET /api/matter", s.handleMatter)
	mux.HandleFunc("GET /api/matter/qr.svg", s.wrap(s.handleMatterQR))
	mux.HandleFunc("GET /api/groups", s.wrap(s.handleListGroups))
	mux.HandleFunc("POST /api/groups", s.wrap(s.handleCreateGroup))
	mux.HandleFunc("DELETE /api/groups/{name}", s.wrap(s.handleDeleteGroup))
	mux.HandleFunc("PUT /api/groups/{name}/schedules", s.wrap(s.handlePutGroupSchedules))
	mux.HandleFunc("POST /api/groups/{name}/on", s.wrap(s.handleGroupPower(true)))
	mux.HandleFunc("POST /api/groups/{name}/off", s.wrap(s.handleGroupPower(false)))

	// OpenAPI spec, always served fresh from source.
	if raw, err := os.ReadFile(filepath.Join("api", "openapi.yaml")); err == nil {
		mux.HandleFunc("GET /api/openapi.yaml", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/yaml")
			_, _ = w.Write(raw)
		})
	}

	// Frontend: embedded webui if built, else a hint page.
	static, err := fs.Sub(webFS, "webui")
	if err != nil {
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, "frontend not built (see web/README.md)", http.StatusNotFound)
		})
		return
	}
	fileServer := http.FileServer(http.FS(static))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		// SPA fallback: unknown non-API paths serve index.html; unknown
		// API paths get a JSON 404 so clients never see the web app.
		if strings.HasPrefix(r.URL.Path, "/api/") {
			writeErr(w, &apiErr{status: http.StatusNotFound, msg: "not found: " + r.URL.Path})
			return
		}
		path := strings.TrimPrefix(r.URL.Path, "/")
		if path == "" {
			path = "index.html"
		}
		if _, err := fs.Stat(static, path); err != nil {
			data, err := fs.ReadFile(static, "index.html")
			if err != nil {
				http.Error(w, "frontend not built (see web/README.md)", http.StatusNotFound)
				return
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write(data)
			return
		}
		fileServer.ServeHTTP(w, r)
	})
}

// wrap turns handler errors into JSON with sensible status codes.
func (s *server) wrap(h func(http.ResponseWriter, *http.Request) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if err := h(w, r); err != nil {
			writeErr(w, err)
		}
	}
}

// apiErr carries an HTTP status alongside a message.
type apiErr struct {
	status int
	msg    string
}

func (e *apiErr) Error() string { return e.msg }

func writeErr(w http.ResponseWriter, err error) {
	var ae *apiErr
	if !errors.As(err, &ae) {
		ae = &apiErr{status: http.StatusInternalServerError, msg: err.Error()}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(ae.status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": ae.msg})
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// --- handlers ---------------------------------------------------------------

func (s *server) handleState(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.hub.State())
}

func (s *server) handleHomeKit(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.hk.status())
}

func (s *server) handleHomeKitQR(w http.ResponseWriter, r *http.Request) error {
	if s.hk == nil {
		return &apiErr{status: http.StatusNotFound, msg: "HomeKit bridge is not enabled (start zuliserver with -homekit)"}
	}
	svg, err := qrSVG(s.hk.setupURI())
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "image/svg+xml")
	w.Header().Set("Cache-Control", "no-store")
	_, err = w.Write(svg)
	return err
}

func (s *server) handleEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")

	ch, unsub := s.hub.Subscribe()
	defer unsub()

	// Initial state, then updates; ping periodically so proxies keep us alive.
	writeEvent(w, s.hub.State())
	flusher.Flush()
	ping := time.NewTicker(20 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case st := <-ch:
			writeEvent(w, st)
			flusher.Flush()
		case <-ping.C:
			_, _ = fmt.Fprint(w, ": ping\n\n")
			flusher.Flush()
		}
	}
}

func writeEvent(w http.ResponseWriter, st hub.State) {
	data, _ := json.Marshal(st)
	_, _ = fmt.Fprintf(w, "event: state\ndata: %s\n\n", data)
}

// keyFrom returns the {key} path value.
func keyFrom(r *http.Request) string { return r.PathValue("key") }

func (s *server) handleConnect(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if _, ok := s.hub.FindPlug(key); !ok {
		return &apiErr{status: http.StatusNotFound, msg: fmt.Sprintf("plug %q not in registry", key)}
	}
	// Connect keeps any other plug's live link; only this plug's own stale
	// link (if any) is replaced.
	if err := s.hub.Connect(key); err != nil {
		return err
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleDisconnect(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.hub.Disconnect(key); err != nil {
		return err
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleOn(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.requireLinked(key); err != nil {
		return err
	}
	var body struct {
		Brightness *int `json:"brightness"`
	}
	if r.ContentLength > 0 {
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
		}
	}
	brightness := 0
	if body.Brightness != nil {
		brightness = *body.Brightness
	}
	if err := s.hub.On(key, brightness); err != nil {
		return err
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleOff(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.requireLinked(key); err != nil {
		return err
	}
	if err := s.hub.Off(key); err != nil {
		return err
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

// handlePlugPower turns a plug on or off via body {"on": bool}. Unlike
// /on and /off (which require the plug to already hold a live link), this
// connects the plug first when it has no link and keeps it afterwards —
// what the UI's per-plug switch drives.
func (s *server) handlePlugPower(w http.ResponseWriter, r *http.Request) error {
	var body struct {
		On *bool `json:"on"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	if body.On == nil {
		return &apiErr{status: http.StatusBadRequest, msg: `missing "on" field`}
	}
	key := keyFrom(r)
	if _, ok := s.hub.FindPlug(key); !ok {
		return &apiErr{status: http.StatusNotFound, msg: fmt.Sprintf("plug %q not in registry", key)}
	}
	if err := s.hub.PowerPlug(key, *body.On); err != nil {
		return &apiErr{status: http.StatusBadGateway, msg: err.Error()}
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleRefresh(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.requireLinked(key); err != nil {
		return err
	}
	if err := s.hub.Refresh(key); err != nil {
		return err
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleDeviceSchedules(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.requireLinked(key); err != nil {
		return err
	}
	scheds, err := s.hub.DeviceSchedules(key)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"schedules": scheds})
	return nil
}

func (s *server) handleGetDesired(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	st, stored, err := s.hub.Desired(key)
	if err != nil {
		return &apiErr{status: http.StatusNotFound, msg: err.Error()}
	}
	writeJSON(w, http.StatusOK, map[string]any{"state": st, "stored": stored})
	return nil
}

func (s *server) handlePutDesired(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	var st zuli.DesiredState
	if err := json.NewDecoder(r.Body).Decode(&st); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	if err := s.hub.SetDesired(key, st); err != nil {
		if strings.Contains(err.Error(), "not in registry") {
			return &apiErr{status: http.StatusNotFound, msg: err.Error()}
		}
		return &apiErr{status: http.StatusBadRequest, msg: err.Error()}
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, map[string]any{"state": st, "stored": true})
	return nil
}

func (s *server) handleSync(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	if err := s.requireLinked(key); err != nil {
		return err
	}
	report, err := s.hub.SyncWithReport(key)
	if err != nil {
		return err
	}
	s.hub.Broadcast()
	st := s.hub.State()
	st.Sync = &report
	writeJSON(w, http.StatusOK, st)
	return nil
}

func (s *server) handleSetAuto(w http.ResponseWriter, r *http.Request) error {
	var body struct {
		Enabled bool `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	s.hub.SetAuto(body.Enabled)
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handleRename(w http.ResponseWriter, r *http.Request) error {
	key := keyFrom(r)
	var body struct {
		Name string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	if err := s.hub.Rename(key, body.Name); err != nil {
		if strings.Contains(err.Error(), "no registry entry") {
			return &apiErr{status: http.StatusNotFound, msg: err.Error()}
		}
		return &apiErr{status: http.StatusBadRequest, msg: err.Error()}
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

// requireLinked returns 409 when the plug holds no live link.
func (s *server) requireLinked(key string) error {
	if !s.hub.IsLinked(key) {
		return &apiErr{status: http.StatusConflict, msg: fmt.Sprintf("plug %q is not connected", key)}
	}
	return nil
}

// --- groups -----------------------------------------------------------------

func (s *server) handleListGroups(w http.ResponseWriter, r *http.Request) error {
	writeJSON(w, http.StatusOK, map[string]any{"groups": s.hub.Groups()})
	return nil
}

func (s *server) handleCreateGroup(w http.ResponseWriter, r *http.Request) error {
	var body struct {
		Name string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	g, err := s.hub.CreateGroup(body.Name)
	if err != nil {
		if strings.Contains(err.Error(), "already exists") {
			return &apiErr{status: http.StatusConflict, msg: err.Error()}
		}
		return &apiErr{status: http.StatusBadRequest, msg: err.Error()}
	}
	s.hub.Broadcast()
	st := s.hub.State()
	writeJSON(w, http.StatusOK, map[string]any{"group": g, "state": st})
	return nil
}

func (s *server) handleDeleteGroup(w http.ResponseWriter, r *http.Request) error {
	if err := s.hub.DeleteGroup(r.PathValue("name")); err != nil {
		return &apiErr{status: http.StatusNotFound, msg: err.Error()}
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func (s *server) handlePutGroupSchedules(w http.ResponseWriter, r *http.Request) error {
	var body struct {
		Schedules []zuli.Schedule `json:"schedules"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	results, err := s.hub.SetGroupSchedules(r.PathValue("name"), body.Schedules)
	if err != nil {
		if strings.Contains(err.Error(), "not found") {
			return &apiErr{status: http.StatusNotFound, msg: err.Error()}
		}
		return &apiErr{status: http.StatusBadRequest, msg: err.Error()}
	}
	s.hub.Broadcast()
	st := s.hub.State()
	writeJSON(w, http.StatusOK, map[string]any{"results": results, "state": st})
	return nil
}

func (s *server) handleGroupPower(on bool) func(http.ResponseWriter, *http.Request) error {
	return func(w http.ResponseWriter, r *http.Request) error {
		results, err := s.hub.GroupPower(r.PathValue("name"), on)
		if err != nil {
			return &apiErr{status: http.StatusNotFound, msg: err.Error()}
		}
		s.hub.Broadcast()
		st := s.hub.State()
		writeJSON(w, http.StatusOK, map[string]any{"results": results, "state": st})
		return nil
	}
}

// handleSetPlugGroup assigns a plug to a group, or (with a null/empty
// group) removes it from its group.
func (s *server) handleSetPlugGroup(w http.ResponseWriter, r *http.Request) error {
	var body struct {
		Group *string `json:"group"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		return &apiErr{status: http.StatusBadRequest, msg: "bad JSON: " + err.Error()}
	}
	key := keyFrom(r)
	if body.Group == nil || *body.Group == "" {
		if err := s.hub.UnassignPlug(key); err != nil {
			return &apiErr{status: http.StatusNotFound, msg: err.Error()}
		}
	} else {
		if err := s.hub.AssignPlug(key, *body.Group); err != nil {
			if strings.Contains(err.Error(), "not in registry") {
				return &apiErr{status: http.StatusNotFound, msg: err.Error()}
			}
			return &apiErr{status: http.StatusBadRequest, msg: err.Error()}
		}
	}
	s.hub.Broadcast()
	writeJSON(w, http.StatusOK, s.hub.State())
	return nil
}

func resolveDir(flagDir string) (string, error) {
	if flagDir != "" {
		return flagDir, nil
	}
	if dir := os.Getenv("ZULI_STATE_DIR"); dir != "" {
		return dir, nil
	}
	base, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("state dir: %w (use -dir or set ZULI_STATE_DIR)", err)
	}
	return filepath.Join(base, "zuli-go"), nil
}
