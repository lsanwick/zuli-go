# Apple Home and Home Assistant

Zuli plugs only speak Bluetooth LE, and each plug accepts one BLE client at
a time. `zuliserver` is that one client: run it on an always-on machine with
Bluetooth near the plugs (a Raspberry Pi works well), and let everything
else talk to `zuliserver` over the LAN. Do not also run the iOS app, `zulictl`
or other BLE tools against the same plugs while it is running.

There are three ways in:

| Option | Use it for |
| --- | --- |
| HomeKit bridge (`-homekit`) | Apple Home, Siri, Home automations. |
| Home Assistant HomeKit Controller | Home Assistant, no YAML, local push updates. |
| REST API + SSE | Home Assistant YAML, scripts, anything else. |
| Matter bridge (`matter/`) | Google Home, Alexa, SmartThings, Home Assistant's Matter integration. See [google-home.md](google-home.md). |

## HomeKit bridge

Start the server with `-homekit`:

```bash
./zuliserver -homekit
```

On start it prints the bridge's setup code and, while unpaired, a QR code:

```
zuliserver: HomeKit bridge "Zuli Bridge", setup code 123-45-678 (X-HM://…)
```

In the Home app on an iPhone or Mac on the same network, choose
**Add Accessory**, scan the QR code (or choose **More options…** and enter
the code), and accept the "uncertified accessory" warning.

- Every plug in the registry appears as an **Outlet**. A plug that the
  server has seen in dimmable mode appears as a **Lightbulb** with
  brightness instead.
- Switching a plug in Home goes through the same hub calls as the web UI:
  the server connects the plug if needed and keeps the link.
- State changes from the web UI, the REST API, schedules or auto mode show
  up in Home within a few seconds.
- When a new plug is discovered, or a plug's mode changes, the bridge
  republishes its accessory list (Home picks it up automatically).

Flags:

| Flag | Default | Meaning |
| --- | --- | --- |
| `-homekit` | off | Enable the bridge. |
| `-homekit-addr` | `:51826` | HAP listen address (TCP). |
| `-homekit-pin` | random | Setup code, 8 digits. A random code is created on first start and kept. |
| `-homekit-name` | `Zuli Bridge` | Bridge name shown during pairing. |

Pairing state (bridge keys, paired controllers, setup code) lives in
`<state dir>/homekit/`. Keep that directory to stay paired across restarts
and upgrades. To start over, remove the bridge in the Home app, stop the
server and delete the directory.

The bridge is found through Bonjour (mDNS), so the server and the phone must
be on the same LAN segment, and UDP 5353 plus the HAP port must not be
blocked by a firewall.

## Home Assistant: HomeKit Controller

Home Assistant's built-in
[HomeKit Device](https://www.home-assistant.io/integrations/homekit_controller/)
integration can pair with the bridge directly. You get one switch (or light)
entity per plug, with local push updates and no YAML.

1. Start `zuliserver -homekit`.
2. A HomeKit bridge can only be paired with one controller ecosystem at a
   time. If it is already in the Apple Home app, remove it there first.
3. In Home Assistant, go to **Settings → Devices & services**. The bridge is
   usually discovered automatically as "Zuli Bridge"; otherwise choose
   **Add integration → HomeKit Device**.
4. Enter the setup code that `zuliserver` printed.

If you want the plugs in both Apple Home and Home Assistant, pair the bridge
with Home Assistant, then re-export the entities to Apple Home with Home
Assistant's own HomeKit Bridge integration. Or pair the bridge with Apple
Home and use the REST API below for Home Assistant.

## Home Assistant: REST API

The REST API is described in [`api/openapi.yaml`](../api/openapi.yaml) and
served at `http://<server>:8737/api/openapi.yaml`. The calls that matter for
home automation are:

| Call | Effect |
| --- | --- |
| `GET /api/state` | Every plug (`plugs[]`, with `key`, `name`, `power`) and the live state of connected plugs (`snapshot.live[key]`: `on`, `brightness`, `power.power_mw`). |
| `POST /api/plugs/{key}/power` with `{"on": true}` | Turn a plug on or off, connecting it first if needed. |
| `POST /api/plugs/{key}/on` with `{"brightness": 40}` | Turn a connected plug on at a brightness (dimmable mode). |
| `POST /api/groups/{name}/on`, `/off` | Switch a whole group. |
| `GET /api/events` | Server-Sent Events. Each event is a full `State` document, pushed on every change. |

`{key}` is the plug's serial (or its address until the serial is known); read
it from `GET /api/state`.

A [RESTful switch](https://www.home-assistant.io/integrations/switch.rest/)
per plug, in `configuration.yaml`:

```yaml
switch:
  - platform: rest
    name: Desk lamp
    resource: http://zuli-pi.local:8737/api/plugs/SERIAL/power
    state_resource: http://zuli-pi.local:8737/api/state
    method: post
    headers:
      Content-Type: application/json
    body_on: '{"on": true}'
    body_off: '{"on": false}'
    is_on_template: >-
      {% set live = value_json.snapshot.live.get('SERIAL') %}
      {% if live %}{{ live.on }}{% else %}
      {{ (value_json.plugs | selectattr('key', 'eq', 'SERIAL') | map(attribute='power') | first) == true }}
      {% endif %}
    scan_interval: 30
```

Power draw of a connected plug, as a
[RESTful sensor](https://www.home-assistant.io/integrations/sensor.rest/):

```yaml
sensor:
  - platform: rest
    name: Desk lamp power
    resource: http://zuli-pi.local:8737/api/state
    unit_of_measurement: W
    device_class: power
    value_template: >-
      {% set live = value_json.snapshot.live.get('SERIAL') %}
      {{ (live.power.power_mw / 1000) | round(1) if live and live.power else none }}
    scan_interval: 60
```

The REST integrations poll. For push updates without HomeKit Controller,
consume `GET /api/events` from a small script or an add-on (for example
Node-RED's SSE node) and forward changes to Home Assistant.

The API has no authentication. Keep `zuliserver` on a trusted LAN or behind
Tailscale; do not expose it to the internet.
