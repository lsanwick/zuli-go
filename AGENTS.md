# Repository Instructions

## Git workflow (required)

- **Every new change must be committed and pushed to the remote repository
  (`origin`) before the task is considered done.** Do not leave work sitting
  uncommitted in the working tree at the end of a session.
- Commit messages: short imperative summary of what changed.
- Only stage files relevant to the change.

## Project layout

- Root is the Golang module `github.com/lsanwick/zuli-go`: `zuli/` is the
  BLE library for Zuli smart plugs (import `github.com/lsanwick/zuli-go/zuli`),
  `internal/hub` (scan/connect/sync/SSE), `cmd/zuliserver`
  (REST API + embedded React UI, single binary), plus CLIs (`zulictl`,
  `zuliscan`, `zulitui`, `advdebug`) under `cmd/`.
- `probe/` — Python/bleak scripts used to reverse-engineer the protocol
  (see `probe/README.md`); protocol reference lives in the repo wiki.
- `matter/` — Matter bridge sidecar (Node/TypeScript, matter.js) for Google
  Home; talks only to zuliserver's REST API, never BLE. Commands run from
  `matter/`: `npm run build`, `npm test` (vitest). Docs: `docs/google-home.md`.
- `web/` — React + Vite + TypeScript + Tailwind 4 + Mantine frontend.
  Commands run from `web/`: `pnpm lint` (oxlint), `pnpm test` (vitest),
  `pnpm build:go` (builds UI into `cmd/zuliserver/webui/`; built assets are
  gitignored).
- Server dev loop: `pnpm build:go` in `web/`, then `go build -o /tmp/zuliserver
  ./cmd/zuliserver` from the repo root, restart the binary (default port
  8737).
- `install.sh` — the `curl | bash` installer for the Pi. It installs whatever
  is on `main` (or the latest release), so changes are live once pushed. It
  relies on `/api/state` (`plugs`, `auto_note`), `/api/homekit`
  (`setup_code`, `paired`) and the pairing lines and QR codes that
  `zuliserver` and `zuli-matter` print; keep them in sync.
  `scripts/build-release.sh` builds the release files it downloads.
- API contract lives in `api/openapi.yaml`; keep it in sync with
  `cmd/zuliserver` handlers.

## Hardware safety

- Only one BLE connection at a time: never run BLE clients (zulictl,
  zuliscan, zulitui, zuliserver) concurrently with each other or with any
  other BLE tooling.
- When live-testing against a plug, leave it in a benign end state
  (disconnected; power off unless the test requires otherwise).