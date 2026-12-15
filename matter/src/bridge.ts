// The Matter side: one Aggregator endpoint with a bridged endpoint per plug.
// Controller writes become zuliserver REST calls; zuliserver's event stream
// pushes plug state back into the attributes.

import { Endpoint } from "@matter/main";
import { BridgedDeviceBasicInformationServer } from "@matter/main/behaviors";
import { DimmableLightDevice, DimmableLightRequirements, OnOffPlugInUnitDevice } from "@matter/main/devices";
import {
    endpointId,
    isLinked,
    label,
    noteModes,
    planCommand,
    plugSpecs,
    plugView,
    type PlugSpec,
    type ZuliState,
} from "./mapping.js";
import type { ZuliClient } from "./zuli.js";

/** Groups the OnOff + Level writes a controller sends together. */
const COALESCE_MS = 150;

/**
 * Sets the level at once instead of stepping it over the requested
 * transition time: the plug cannot fade on command, and every step would
 * otherwise be a separate write.
 */
class InstantLevelControlServer extends DimmableLightRequirements.LevelControlServer {
    override moveToLevelLogic(level: number, _transitionTime: unknown, withOnOff: boolean, options?: any) {
        return super.moveToLevelLogic(level, null, withOnOff, options);
    }
}

const PlugDevice = OnOffPlugInUnitDevice.with(BridgedDeviceBasicInformationServer);
const DimmerDevice = DimmableLightDevice.with(BridgedDeviceBasicInformationServer, InstantLevelControlServer);

/** Endpoint state that a controller write is compared with. */
interface Applied {
    on: boolean | null;
    level: number | null;
}

class BridgedPlug {
    readonly endpoint: Endpoint;
    /** Last value pushed from zuliserver; a change to the same value is ours. */
    readonly applied: Applied = { on: null, level: null };
    #wantOn = false;
    #wantLevel: number | null = null;
    #levelChanged = false;
    #timer: NodeJS.Timeout | undefined;
    #inFlight = false;
    #again = false;
    /** A controller write is pending or in flight: do not apply hub state. */
    busy = false;

    constructor(
        readonly spec: PlugSpec,
        private readonly bridge: Bridge,
    ) {
        const info = {
            nodeLabel: label(spec.name),
            productName: "Zuli Smartplug",
            productLabel: label(spec.name, 64),
            vendorName: "Zuli",
            serialNumber: label(spec.serial),
            uniqueId: label(`zuli-${spec.key}`),
            reachable: true,
        };
        const id = endpointId(spec);
        this.endpoint = spec.dimmable
            ? new Endpoint(DimmerDevice, {
                  id,
                  bridgedDeviceBasicInformation: info,
                  levelControl: { minLevel: 1, maxLevel: 254 },
              })
            : new Endpoint(PlugDevice, { id, bridgedDeviceBasicInformation: info });
    }

    /** Hooks the attribute events; call once the endpoint is installed. */
    listen() {
        const ev = this.endpoint.events as any;
        ev.onOff.onOff$Changed.on((value: boolean) => {
            if (value === this.applied.on && !this.busy) return;
            this.#wantOn = value;
            if (value && this.#wantLevel === null) {
                this.#wantLevel = this.applied.level;
            }
            this.#schedule();
        });
        if (this.spec.dimmable) {
            ev.levelControl.currentLevel$Changed.on((value: number | null) => {
                if (value === null || (value === this.applied.level && !this.busy)) return;
                this.#wantLevel = value;
                this.#levelChanged = true;
                // Matter's "with OnOff" level commands also switch on; read it back.
                this.#wantOn = (this.endpoint.state as any).onOff.onOff;
                this.#schedule();
            });
        }
    }

    #schedule() {
        this.busy = true;
        if (this.#inFlight) {
            this.#again = true;
            return;
        }
        clearTimeout(this.#timer);
        this.#timer = setTimeout(() => void this.#flush(), COALESCE_MS);
    }

    async #flush() {
        this.#inFlight = true;
        const on = this.#wantOn;
        const level = this.#wantLevel;
        const levelChanged = this.#levelChanged;
        this.#levelChanged = false;
        const cmd = planCommand(this.spec.dimmable, on, level, levelChanged);
        try {
            await this.bridge.run(this.spec.key, cmd);
            console.log(`zuli-matter: ${this.spec.name}: ${cmd.kind === "on" ? `on at ${cmd.brightness}%` : cmd.on ? "on" : "off"}`);
        } catch (e) {
            console.error(`zuli-matter: ${this.spec.name}: ${(e as Error).message}`);
        }
        this.#inFlight = false;
        if (this.#again) {
            this.#again = false;
            this.#timer = setTimeout(() => void this.#flush(), COALESCE_MS);
            return;
        }
        this.busy = false;
        // Push the server's view back, which also reverts a failed write.
        await this.bridge.refresh();
    }

    /** Applies zuliserver state to the attributes. */
    async apply(st: ZuliState) {
        if (this.busy) return;
        const view = plugView(st, this.spec.key);
        if (!view) return;
        const patch: Record<string, unknown> = {};
        const cur = this.endpoint.state as any;
        this.applied.on = view.on;
        if (cur.onOff.onOff !== view.on) patch.onOff = { onOff: view.on };
        if (this.spec.dimmable && view.level !== null) {
            this.applied.level = view.level;
            if (cur.levelControl.currentLevel !== view.level) patch.levelControl = { currentLevel: view.level };
        }
        this.#wantOn = view.on;
        this.#wantLevel = this.applied.level;
        if (Object.keys(patch).length > 0) {
            await this.endpoint.set(patch as any);
        }
    }
}

export class Bridge {
    readonly plugs = new Map<string, BridgedPlug>();
    #last: ZuliState | undefined;
    #queue: Promise<void> = Promise.resolve();

    constructor(
        private readonly aggregator: Endpoint,
        private readonly client: ZuliClient,
        private readonly modes: Record<string, number>,
        private readonly saveModes: () => void,
    ) {}

    /** Runs one REST command, connecting a dimmable plug first if needed. */
    async run(key: string, cmd: ReturnType<typeof planCommand>) {
        if (cmd.kind === "power") return this.client.power(key, cmd.on);
        const st = this.#last ?? (await this.client.state());
        if (!isLinked(st, key)) await this.client.connect(key);
        return this.client.on(key, cmd.brightness);
    }

    async refresh() {
        try {
            this.update(await this.client.state());
        } catch (e) {
            console.error(`zuli-matter: ${(e as Error).message}`);
        }
    }

    /** Queues a State document; updates are applied one at a time. */
    update(st: ZuliState) {
        this.#last = st;
        this.#queue = this.#queue.then(() => this.#sync(st)).catch(e => console.error("zuli-matter: sync:", e));
        return this.#queue;
    }

    async #sync(st: ZuliState) {
        if (noteModes(st, this.modes)) this.saveModes();
        const specs = plugSpecs(st, this.modes);
        const want = new Map(specs.map(s => [endpointId(s), s]));

        for (const [id, plug] of this.plugs) {
            if (!want.has(id)) {
                console.log(`zuli-matter: removing ${plug.spec.name} (${id})`);
                this.plugs.delete(id);
                await plug.endpoint.delete();
            }
        }
        for (const [id, spec] of want) {
            let plug = this.plugs.get(id);
            if (!plug) {
                console.log(`zuli-matter: adding ${spec.name} as ${spec.dimmable ? "dimmable light" : "on/off plug-in unit"} (${id})`);
                plug = new BridgedPlug(spec, this);
                await this.aggregator.add(plug.endpoint);
                plug.listen();
                this.plugs.set(id, plug);
            } else if (plug.spec.name !== spec.name) {
                plug.spec.name = spec.name;
                await plug.endpoint.set({
                    bridgedDeviceBasicInformation: { nodeLabel: label(spec.name) },
                } as any);
            }
            await plug.apply(st);
        }
    }
}
