import { describe, expect, it } from "vitest";
import {
    brightnessToLevel,
    endpointId,
    isLinked,
    label,
    levelToBrightness,
    noteModes,
    planCommand,
    plugSpecs,
    plugView,
    validPasscode,
    type ZuliState,
} from "./mapping.js";

function state(over: Partial<ZuliState> = {}): ZuliState {
    return {
        plugs: [
            { key: "ZSP2", name: "Kitchen Outlet", serial: "ZSP2", power: true },
            { key: "ZSP1", name: "Desk lamp", serial: "ZSP1", power: false },
            { key: "c9:36:ee:e6:e2:c2", power: null },
        ],
        snapshot: {
            connected: true,
            live: { ZSP1: { key: "ZSP1", on: true, brightness: 40, mode: 1 } },
        },
        ...over,
    };
}

describe("level mapping", () => {
    it("maps the Matter range ends to 1 and 100", () => {
        expect(levelToBrightness(1)).toBe(1);
        expect(levelToBrightness(254)).toBe(100);
        expect(levelToBrightness(127)).toBe(50);
        expect(levelToBrightness(0)).toBe(1);
        expect(levelToBrightness(255)).toBe(100);
    });

    it("maps brightness to 1–254", () => {
        expect(brightnessToLevel(100)).toBe(254);
        expect(brightnessToLevel(1)).toBe(3);
        expect(brightnessToLevel(0)).toBe(1);
        expect(brightnessToLevel(50)).toBe(127);
    });

    it("round-trips every brightness", () => {
        for (let b = 1; b <= 100; b++) {
            expect(levelToBrightness(brightnessToLevel(b))).toBe(b);
        }
    });
});

describe("plugSpecs", () => {
    it("lists every plug sorted by key, dimmable from the mode cache", () => {
        const modes: Record<string, number> = {};
        expect(noteModes(state(), modes)).toBe(true);
        expect(modes).toEqual({ ZSP1: 1 });
        expect(noteModes(state(), modes)).toBe(false);
        const specs = plugSpecs(state(), modes);
        expect(specs.map(s => [s.key, s.dimmable])).toEqual([
            ["ZSP1", true],
            ["ZSP2", false],
            ["c9:36:ee:e6:e2:c2", false],
        ]);
        expect(specs[2].name).toBe("Zuli c9:36:ee:e6:e2:c2");
        expect(specs[2].serial).toBe("c9:36:ee:e6:e2:c2");
    });

    it("keeps a cached mode after the plug disconnects", () => {
        const modes = { ZSP2: 1 };
        const st = state({ snapshot: { connected: false, live: null } });
        expect(noteModes(st, modes)).toBe(false);
        expect(plugSpecs(st, modes).find(s => s.key === "ZSP2")?.dimmable).toBe(true);
    });

    it("notes a switch back to on/off mode", () => {
        const modes: Record<string, number> = { ZSP1: 1 };
        const st = state();
        st.snapshot.live!.ZSP1.mode = 0;
        expect(noteModes(st, modes)).toBe(true);
        expect(plugSpecs(st, modes)[0].dimmable).toBe(false);
    });
});

describe("endpointId", () => {
    it("is a safe id that changes with the device type", () => {
        expect(endpointId({ key: "c9:36:ee:e6:e2:c2", dimmable: false })).toBe("plug-c9-36-ee-e6-e2-c2-onoff");
        expect(endpointId({ key: "ZSP1", dimmable: true })).toBe("plug-zsp1-dim");
    });
});

describe("plugView", () => {
    it("prefers live state", () => {
        expect(plugView(state(), "ZSP1")).toEqual({ on: true, level: brightnessToLevel(40) });
    });

    it("falls back to the registry power state", () => {
        expect(plugView(state(), "ZSP2")).toEqual({ on: true, level: null });
    });

    it("has no level while a live plug is off", () => {
        const st = state();
        st.snapshot.live!.ZSP1 = { key: "ZSP1", on: false, brightness: 0, mode: 1 };
        expect(plugView(st, "ZSP1")).toEqual({ on: false, level: null });
    });

    it("is null when unknown", () => {
        expect(plugView(state(), "c9:36:ee:e6:e2:c2")).toBeNull();
        expect(plugView(state(), "nope")).toBeNull();
    });

    it("tells linked plugs apart", () => {
        expect(isLinked(state(), "ZSP1")).toBe(true);
        expect(isLinked(state(), "ZSP2")).toBe(false);
    });
});

describe("planCommand", () => {
    it("switches on/off plugs with /power", () => {
        expect(planCommand(false, true, 200, true)).toEqual({ kind: "power", on: true });
        expect(planCommand(false, false, null, false)).toEqual({ kind: "power", on: false });
    });

    it("sets brightness on a dimmable plug when the level changed", () => {
        expect(planCommand(true, true, 254, true)).toEqual({ kind: "on", brightness: 100 });
        expect(planCommand(true, true, 64, true)).toEqual({ kind: "on", brightness: 25 });
    });

    it("uses /power for a plain on or any off", () => {
        expect(planCommand(true, true, 64, false)).toEqual({ kind: "power", on: true });
        expect(planCommand(true, false, 64, true)).toEqual({ kind: "power", on: false });
        expect(planCommand(true, true, null, true)).toEqual({ kind: "power", on: true });
    });
});

describe("label", () => {
    it("truncates to 32 bytes without splitting characters", () => {
        expect(label("short")).toBe("short");
        expect(label("x".repeat(40))).toBe("x".repeat(32));
        const s = label("é".repeat(20));
        expect(Buffer.byteLength(s)).toBeLessThanOrEqual(32);
        expect(s).toBe("é".repeat(16));
    });
});

describe("validPasscode", () => {
    it("rejects trivial and out-of-range codes", () => {
        expect(validPasscode(20202021)).toBe(true);
        expect(validPasscode(12345678)).toBe(false);
        expect(validPasscode(11111111)).toBe(false);
        expect(validPasscode(0)).toBe(false);
        expect(validPasscode(99999999)).toBe(false);
        expect(validPasscode(1.5)).toBe(false);
    });
});
