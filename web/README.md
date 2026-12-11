# Zuli web UI

Mobile-first React app for the Zuli smart plug server. Vite + React +
TypeScript, Tailwind CSS 4, Mantine components. Talks to `zuliserver`
through the REST + SSE contract in [`../api/openapi.yaml`](../api/openapi.yaml)
(see `src/api.ts` for the typed client).

## Develop

```sh
pnpm install
pnpm dev        # http://localhost:5173, proxies /api to localhost:8737
pnpm test       # vitest smoke test
pnpm lint
```

Run `zuliserver` locally (default port `:8737`) for the dev proxy to hit.

## Build into the Go binary

```sh
pnpm build:go
```

This builds `dist/` and copies it into `../cmd/zuliserver/webui/`, which
the server embeds with `//go:embed all:webui`. Then rebuild and restart
`zuliserver` to serve the new UI.
