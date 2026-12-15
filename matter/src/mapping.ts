// Pure mapping between zuliserver's State document and the Matter model.
// Kept free of matter.js imports so it can be unit tested on its own.

/** zuli.ModeDimmable: the plug dims (leading-edge) instead of switching. */
export const MODE_DIMMABLE = 1;

/** Subset of zuliserver's GET /api/state document that the bridge reads. */
export interface ZuliState {
    plugs: ZuliPlug[];
    snapshot: { connected: boolean; live: Record<string, ZuliLive> | null };
}

export interface ZuliPlug {
    key: string;
    name?: string;
    serial?: string;
    /** Last known relay state; absent while unknown. */
    power?: boolean | null;
}

export interface ZuliLive {
    key: string;
    on: boolean;
    /** 0–100 */
    brightness: number;
    mode: number;
}

/** One bridged endpoint the registry calls for. */
export interface PlugSpec {
    key: string;
    name: string;
    serial: string;
    dimmable: boolean;
}

/** Plug state as Matter sees it. level is null when unknown. */
export interface PlugView {
    on: boolean;
    level: number | null;
}

/** A REST call that realises a Matter write. */
export type Command =
    | { kind: "power"; on: boolean }
    | { kind: "on"; brightness: number };

function clamp(n: number, lo: number, hi: number): number {
    return Math.min(hi, Math.max(lo, n));
}

/** Matter CurrentLevel (1–254) to Zuli brightness (1–100). */
export function levelToBrightness(level: number): number {
    return clamp(Math.round((level * 100) / 254), 1, 100);
}

/** Zuli brightness (1–100) to Matter CurrentLevel (1–254). */
export function brightnessToLevel(brightness: number): number {
    return clamp(Math.round((brightness * 254) / 100), 1, 254);
}

/**
 * Records the mode of every linked plug in modes (the cache that survives
 * restarts, like zuliserver's homekit/modes.json). Returns whether it changed.
 */
export function noteModes(state: ZuliState, modes: Record<string, number>): boolean {
    let changed = false;
    for (const [key, live] of Object.entries(state.snapshot.live ?? {})) {
        if (modes[key] !== live.mode) {
            modes[key] = live.mode;
            changed = true;
        }
    }
    return changed;
}

/** Endpoints for every plug in the registry, sorted by key. */
export function plugSpecs(state: ZuliState, modes: Record<string, number>): PlugSpec[] {
    return state.plugs
        .map(p => ({
            key: p.key,
            name: p.name || `Zuli ${p.key}`,
            serial: p.serial || p.key,
            dimmable: modes[p.key] === MODE_DIMMABLE,
        }))
        .sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0));
}

/**
 * Matter endpoint id for a plug. It includes the device type, so a mode
 * change gives a new endpoint instead of retyping a stored one.
 */
export function endpointId(spec: Pick<PlugSpec, "key" | "dimmable">): string {
    const safe = spec.key.toLowerCase().replace(/[^a-z0-9]+/g, "-");
    return `plug-${safe}-${spec.dimmable ? "dim" : "onoff"}`;
}

/** Current state of one plug, or null if the server does not know it yet. */
export function plugView(state: ZuliState, key: string): PlugView | null {
    const live = state.snapshot.live?.[key];
    if (live) {
        return {
            on: live.on,
            level: live.on && live.brightness > 0 ? brightnessToLevel(live.brightness) : null,
        };
    }
    const plug = state.plugs.find(p => p.key === key);
    if (plug && typeof plug.power === "boolean") {
        return { on: plug.power, level: null };
    }
    return null;
}

/** Whether the plug holds a live BLE link (needed before POST /on). */
export function isLinked(state: ZuliState, key: string): boolean {
    return !!state.snapshot.live?.[key];
}

/**
 * The REST call for what a controller asked for. levelChanged says the
 * controller set CurrentLevel in this batch of writes; otherwise a plain
 * power-on lets the plug use its configured brightness.
 */
export function planCommand(dimmable: boolean, on: boolean, level: number | null, levelChanged: boolean): Command {
    if (on && dimmable && levelChanged && level !== null) {
        return { kind: "on", brightness: levelToBrightness(level) };
    }
    return { kind: "power", on };
}

/** Matter string attributes (labels, serials) are limited to 32 bytes. */
export function label(s: string, max = 32): string {
    const b = Buffer.from(s, "utf8");
    if (b.length <= max) return s;
    let out = s;
    while (Buffer.byteLength(out, "utf8") > max) out = out.slice(0, -1);
    return out;
}

const INVALID_PASSCODES = new Set([
    0, 11111111, 22222222, 33333333, 44444444, 55555555, 66666666, 77777777, 88888888, 99999999, 12345678,
    87654321,
]);

/** Matter setup passcodes are 1–99999998, minus a list of trivial ones. */
export function validPasscode(n: number): boolean {
    return Number.isInteger(n) && n >= 1 && n <= 99999998 && !INVALID_PASSCODES.has(n);
}
