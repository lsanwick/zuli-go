# Google Home (and other Matter controllers)

Google Home cannot use the HomeKit bridge. Its local route is **Matter**, so
the repository has a small Matter bridge, [`matter/`](../matter/README.md),
that runs next to `zuliserver` and talks to it over the REST API. The
bridge never uses Bluetooth: `zuliserver` stays the one BLE client.

Matter allows several controllers on one device ("multi-admin"). After you
add the bridge to Google Home you can share it with Apple Home, Alexa,
SmartThings or Home Assistant too. The HomeKit bridge (`-homekit`) keeps
working next to it, but don't add the same plugs to Apple Home twice.

What you get in Google Home:

- One device per plug: an **outlet** (On/Off Plug-in Unit), or a **light**
  with brightness for a plug that `zuliserver` has seen in dimmable mode.
- The bridge itself shows up as an inert "Control Bridge" device.
- Changes made elsewhere (web UI, schedules, auto mode, HomeKit) show up in
  Google Home within a few seconds.

## Requirements

- **A Google Home hub.** It acts as the Matter controller. Google's list of
  Matter hubs: Google Home, Google Home Mini, Nest Mini, Nest Audio, Nest
  Hub (1st and 2nd gen), Nest Hub Max, Google TV Streamer (4K) and Nest
  Wifi Pro. The Zuli bridge runs over Wi-Fi or Ethernet, so a Thread border
  router is not needed.
- **The same LAN.** The Pi, the hub and the phone must be on one network
  segment, with **IPv6 enabled** (link-local is enough; Matter runs over
  IPv6) and **mDNS** (UDP 5353) allowed between them. No client isolation
  on the Wi-Fi.
- **UDP 5540** reachable on the Pi (the Matter port).
- **Node.js 20.19+** on the Pi (Debian 13 / Raspberry Pi OS trixie:
  `sudo apt install nodejs npm`).
- The **Google Home app** on Android or iOS, signed in with the Google
  account you use in the Developer Console below.

## 1. Register the test vendor ID in the Google Home Developer Console

The bridge is not a certified Matter product. It uses the Connectivity
Standards Alliance test vendor ID **0xFFF1**. Google Home only commissions a
test-VID device when a Matter integration with that VID and product ID
exists in your Developer Console project, and only for the developer
accounts of that project.

1. Go to the [Google Home Developer Console](https://console.home.google.com/)
   and sign in with the Google account that owns your Google Home.
2. Create a project (**Create project**), then open it.
3. Choose **Add Matter integration**. Go through **Next: Develop** to
   **Next: Setup**.
4. On **Setup**, enter a product name (for example "Zuli Bridge") and
   choose a device type (**Bridge** if listed; otherwise **Outlet**: the
   type here does not limit what the bridge exposes).
5. On **Configuration**:
   - Vendor ID: choose the test VID **0xFFF1**. Don't select the
     "Alliance-issued vendor ID (to certify)" option.
   - Product ID: **0x8000** (the bridge's default). If you choose another,
     set `ZULI_MATTER_PID` to the same value. The VID and PID in the console
     must match what the bridge advertises, or Google Home refuses it.
6. **Save & continue**. You don't need the Test, Field Trial or
   certification steps: test VIDs are only for development commissioning
   and control, which is all this needs.

A VID/PID pair can be used by only one integration. Other people in the
household can only commission the bridge if they are added as members of
the project. Once the bridge is in your home, anyone in the home can use
the plugs.

## 2. Run the bridge

The [installer](../README.md#install-on-a-raspberry-pi) can set the bridge
up for you: choose **Google Home**. It shows the pairing code at the end, so
you can go straight to step 3. To do it by hand instead:

On the Pi (see [`matter/README.md`](../matter/README.md) for building):

```bash
sudo cp ~/zuli-matter/zuli-matter.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now zuli-matter
journalctl -u zuli-matter -f
```

On first start the bridge creates a random setup code and prints it, with a
QR code, until it is commissioned:

```
zuli-matter: manual pairing code 3497-011-2332, QR payload MT:Y.K9042C00KA0648G00
zuli-matter: not commissioned yet; scan this code in Google Home (or any Matter controller):
```

The setup code, fabrics and keys live in `~/.zuli-matter` of the service
user. Keep that folder to stay commissioned. To start over, remove the
bridge from every controller, stop the service and delete the folder.

## 3. Commission from Google Home

1. In the Google Home app, tap **+** (or **Devices → Add**), then
   **Matter-enabled device** (older versions: **Set up device → New
   device**, then choose the home).
2. Scan the QR code from the journal, or choose **Set up without QR code**
   and enter the 11-digit manual pairing code.
3. Accept the warning that the device is not certified.
4. Pick a room for the bridge. Google Home then adds each plug as its own
   device; assign rooms and names there.

Voice: "Hey Google, turn on Kitchen Outlet", "set Desk lamp to 40 percent".

## Other controllers

- **Share from Google Home:** open the bridge's settings → **Linked Matter
  apps & services** → **Link apps & services**. This shows a new pairing
  code for Apple Home, Alexa, SmartThings or Home Assistant.
- **Home Assistant:** add the **Matter** integration (it runs the Matter
  Server add-on) and use the shared code.

## Troubleshooting

- **"Device not found" / spinner forever:** the phone and hub must be on the
  same Wi-Fi as the Pi, with IPv6 on and mDNS working. Check that the Pi has
  an IPv6 link-local address (`ip -6 addr`) and that the router does not
  isolate clients.
- **"Can't connect" right after scanning:** the VID/PID in the console
  doesn't match the bridge, or you're signed in to the Home app with an
  account that is not a member of the Developer Console project.
- **New plug or mode change:** the bridge adds or replaces the endpoint
  automatically. A plug that switches between on/off and dimmable mode is
  re-added as a new device, so set its room again.
- **Plugs show "Offline":** check that `zuliserver` is running; the bridge
  logs `zuliserver ... not reachable` while it is not.
