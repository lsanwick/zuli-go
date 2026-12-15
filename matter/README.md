# zuli-matter

A Matter bridge for `zuliserver`, written with
[matter.js](https://github.com/project-chip/matter.js). It lets Google Home,
Apple Home, Alexa, Home Assistant and any other Matter controller switch
the Zuli plugs. See [`docs/google-home.md`](../docs/google-home.md) for
setup and commissioning.

The bridge talks only to `zuliserver` over HTTP. It never uses Bluetooth:
each plug accepts one BLE client, and `zuliserver` is that client.

- Every plug in `GET /api/state` becomes a bridged **On/Off Plug-in Unit**.
  A plug that was last seen in dimmable mode becomes a **Dimmable Light**
  (the mode is cached in `modes.json`).
- On/off writes go to `POST /api/plugs/{key}/power`. A brightness write
  connects the plug if needed, then calls `POST /api/plugs/{key}/on` with
  the Matter level (1–254) mapped to 1–100.
- State comes from the `GET /api/events` SSE stream.

## Build and run

Node.js 20.19+ or 22.13+.

```bash
npm ci
npm run build
npm test
ZULI_URL=http://127.0.0.1:8737 node dist/main.js
```

On start it prints the manual pairing code and, until commissioned, a QR
code.

| Variable | Default | Meaning |
| --- | --- | --- |
| `ZULI_URL` | `http://127.0.0.1:8737` | zuliserver base URL. |
| `ZULI_MATTER_STORAGE` | `~/.zuli-matter` | Fabrics, keys, setup code, mode cache. |
| `ZULI_MATTER_PORT` | `5540` | Matter UDP port. |
| `ZULI_MATTER_NAME` | `Zuli Bridge` | Bridge name. |
| `ZULI_MATTER_VID` | `0xFFF1` | Vendor ID (test VID). |
| `ZULI_MATTER_PID` | `0x8000` | Product ID. |
| `ZULI_MATTER_PASSCODE` | random | Setup passcode, kept after first start. |
| `ZULI_MATTER_DISCRIMINATOR` | random | 12-bit discriminator, kept after first start. |

## Deploy to a Raspberry Pi

The dependencies are pure JavaScript, so you can build on another machine
and copy the result:

```bash
npm ci && npm run build
rsync -a --delete --exclude node_modules dist package.json package-lock.json pi@zuli-pi.local:zuli-matter/
ssh pi@zuli-pi.local 'cd zuli-matter && npm ci --omit=dev'
```

Then install [`zuli-matter.service`](zuli-matter.service) as described in
that file.
