// zuli-matter: a Matter bridge for zuliserver.
//
// Runs a Matter Aggregator (bridge) node on the LAN. Every Zuli plug that
// zuliserver knows becomes a bridged On/Off Plug-in Unit, or a Dimmable
// Light when the plug was last seen in dimmable mode. All plug I/O goes
// through zuliserver's REST API; this process never touches Bluetooth.
//
// Configuration is by environment variable (see README.md).

import { randomBytes, randomInt } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { Endpoint, Environment, ServerNode, VendorId } from "@matter/main";
import { AggregatorEndpoint } from "@matter/main/endpoints";
import { Bridge } from "./bridge.js";
import { clearStaleLock } from "./lock.js";
import { label, validPasscode } from "./mapping.js";
import { formatManualCode, serveStatus } from "./status.js";
import { ZuliClient } from "./zuli.js";

const pkg = JSON.parse(readFileSync(new URL("../package.json", import.meta.url), "utf8")) as { version: string };
const env = process.env;
const zuliUrl = env.ZULI_URL ?? "http://127.0.0.1:8737";
const storageDir = env.ZULI_MATTER_STORAGE ?? join(homedir(), ".zuli-matter");
const port = Number(env.ZULI_MATTER_PORT ?? 5540);
const name = env.ZULI_MATTER_NAME ?? "Zuli Bridge";
// 0xFFF1 is a Connectivity Standards Alliance test vendor ID. Google Home
// accepts it only for a Matter integration registered with the same VID
// and PID in the Google Home Developer Console.
const vendorId = Number(env.ZULI_MATTER_VID ?? 0xfff1);
const productId = Number(env.ZULI_MATTER_PID ?? 0x8000);
// Loopback status endpoint read by zuliserver for the web app; "off" disables.
const statusAddr = env.ZULI_MATTER_STATUS ?? "127.0.0.1:5542";

/** Persisted identity and setup code (kept next to the Matter storage). */
interface Setup {
    passcode: number;
    discriminator: number;
    uniqueId: string;
}

function loadSetup(): Setup {
    const path = join(storageDir, "setup.json");
    let setup: Partial<Setup> = {};
    try {
        setup = JSON.parse(readFileSync(path, "utf8"));
    } catch {
        /* first start */
    }
    let changed = false;
    if (env.ZULI_MATTER_PASSCODE && Number(env.ZULI_MATTER_PASSCODE) !== setup.passcode) {
        setup.passcode = Number(env.ZULI_MATTER_PASSCODE);
        changed = true;
    }
    if (env.ZULI_MATTER_DISCRIMINATOR && Number(env.ZULI_MATTER_DISCRIMINATOR) !== setup.discriminator) {
        setup.discriminator = Number(env.ZULI_MATTER_DISCRIMINATOR);
        changed = true;
    }
    if (!validPasscode(setup.passcode ?? 0)) {
        if (setup.passcode !== undefined) throw new Error(`invalid Matter passcode ${setup.passcode}`);
        do setup.passcode = randomInt(1, 99999999);
        while (!validPasscode(setup.passcode));
        changed = true;
    }
    if (!Number.isInteger(setup.discriminator) || setup.discriminator! < 0 || setup.discriminator! > 4095) {
        setup.discriminator = randomInt(0, 4096);
        changed = true;
    }
    if (!setup.uniqueId) {
        setup.uniqueId = randomBytes(8).toString("hex");
        changed = true;
    }
    if (changed) writeFileSync(path, JSON.stringify(setup, null, 2) + "\n", { mode: 0o600 });
    return setup as Setup;
}

function loadModes(): Record<string, number> {
    try {
        return JSON.parse(readFileSync(join(storageDir, "modes.json"), "utf8"));
    } catch {
        return {};
    }
}

async function main() {
    mkdirSync(storageDir, { recursive: true, mode: 0o700 });
    Environment.default.vars.set("storage.path", join(storageDir, "matter"));
    // matter.js logs at debug by default; MATTER_LOG_LEVEL=debug restores it.
    if (!env.MATTER_LOG_LEVEL) Environment.default.vars.set("log.level", "info");
    const setup = loadSetup();
    const modes = loadModes();
    const saveModes = () =>
        writeFileSync(join(storageDir, "modes.json"), JSON.stringify(modes, null, 2) + "\n", { mode: 0o600 });

    const client = new ZuliClient(zuliUrl);
    // Wait for zuliserver, so the first published endpoint set is complete.
    let initial;
    for (let delay = 1000; ; delay = Math.min(delay * 2, 30_000)) {
        try {
            initial = await client.state();
            break;
        } catch (e) {
            console.error(`zuli-matter: zuliserver at ${zuliUrl} not reachable (${(e as Error).message}); retrying`);
            await new Promise(r => setTimeout(r, delay));
        }
    }

    const nodeId = "zuli-bridge";
    const stale = clearStaleLock(join(storageDir, "matter", nodeId));
    if (stale) console.log(`zuli-matter: cleared a storage lock left by an unclean shutdown (pid ${stale})`);
    const server = await ServerNode.create({
        id: nodeId,
        network: { port },
        commissioning: { passcode: setup.passcode, discriminator: setup.discriminator },
        productDescription: { name, deviceType: AggregatorEndpoint.deviceType },
        basicInformation: {
            vendorName: "zuli-go",
            vendorId: VendorId(vendorId),
            nodeLabel: label(name),
            productName: "zuli-matter",
            productLabel: "Zuli plug bridge",
            productId,
            serialNumber: `zuli-${setup.uniqueId}`,
            uniqueId: setup.uniqueId,
            hardwareVersion: 1,
            hardwareVersionString: "1",
            softwareVersion: 1,
            softwareVersionString: pkg.version,
        },
    });
    const aggregator = new Endpoint(AggregatorEndpoint, { id: "aggregator" });
    await server.add(aggregator);

    const bridge = new Bridge(aggregator, client, modes, saveModes);
    await bridge.update(initial);
    await server.start();

    const { qrPairingCode, manualPairingCode } = server.state.commissioning.pairingCodes;
    console.log(
        `zuli-matter: bridge "${name}" (VID 0x${vendorId.toString(16).toUpperCase()}, PID 0x${productId
            .toString(16)
            .toUpperCase()}) on UDP ${port}, ${bridge.plugs.size} plug(s), zuliserver ${zuliUrl}`,
    );
    console.log(`zuli-matter: manual pairing code ${manualPairingCode}, QR payload ${qrPairingCode}`);
    if (server.state.commissioning.commissioned) {
        const n = Object.keys(server.state.commissioning.fabrics).length;
        console.log(`zuli-matter: commissioned to ${n} fabric(s); to add another controller, share it from one that has it`);
    } else {
        // matter.js prints the QR code itself just above.
        console.log("zuli-matter: not commissioned yet; add it in Google Home (or any Matter controller) with the code above");
    }
    if (statusAddr !== "off") {
        serveStatus(statusAddr, () => {
            const c = server.state.commissioning;
            return {
                name,
                commissioned: c.commissioned,
                fabrics: Object.keys(c.fabrics).length,
                manual_code: formatManualCode(c.pairingCodes.manualPairingCode),
                qr_payload: c.pairingCodes.qrPairingCode,
                plugs: bridge.plugs.size,
                vendor_id: vendorId,
                product_id: productId,
            };
        });
    }
    server.lifecycle.commissioned.on(() => console.log("zuli-matter: commissioned"));
    server.events.commissioning.fabricsChanged.on((index, action) =>
        console.log(`zuli-matter: fabric ${index} ${action}`),
    );

    const abort = new AbortController();
    const stop = async () => {
        abort.abort();
        await server.close();
        process.exit(0);
    };
    process.once("SIGINT", stop);
    process.once("SIGTERM", stop);

    await client.follow(st => void bridge.update(st), abort.signal);
}

main().catch(e => {
    console.error("zuli-matter:", e);
    process.exit(1);
});
