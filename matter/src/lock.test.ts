import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { clearStaleLock } from "./lock.js";

describe("clearStaleLock", () => {
    let root: string, dir: string, proc: string;

    const addProcess = (pid: string, tgid: number, ...args: string[]) => {
        mkdirSync(join(proc, pid), { recursive: true });
        writeFileSync(join(proc, pid, "status"), `Name:\tx\nTgid:\t${tgid}\nPid:\t${pid}\n`);
        writeFileSync(join(proc, pid, "cmdline"), args.map(a => a + "\0").join(""));
    };
    const locked = () => existsSync(join(dir, "matter.lock")) && existsSync(join(dir, "matter.pid"));

    beforeEach(() => {
        root = mkdtempSync(join(tmpdir(), "zuli-lock-"));
        dir = join(root, "storage");
        proc = join(root, "proc");
        mkdirSync(dir);
        addProcess("self", 1);
        writeFileSync(join(dir, "matter.lock"), "");
        writeFileSync(join(dir, "matter.pid"), "1332 dcc3b286d8c4c681");
    });
    afterEach(() => rmSync(root, { recursive: true }));

    it("keeps the lock of a running bridge", () => {
        addProcess("1332", 1332, "/usr/bin/node", "dist/main.js");
        expect(clearStaleLock(dir, proc)).toBeUndefined();
        expect(locked()).toBe(true);
    });

    it("clears it when the process is gone", () => {
        expect(clearStaleLock(dir, proc)).toBe(1332);
        expect(existsSync(join(dir, "matter.lock"))).toBe(false);
        expect(existsSync(join(dir, "matter.pid"))).toBe(false);
    });

    it("clears it when the PID is now another program", () => {
        addProcess("1332", 1332, "/usr/sbin/cupsd", "-l");
        expect(clearStaleLock(dir, proc)).toBe(1332);
    });

    it("clears it when the PID is now a thread", () => {
        addProcess("1332", 1162, "/usr/bin/wf-panel-pi");
        expect(clearStaleLock(dir, proc)).toBe(1332);
    });

    it("leaves it alone without /proc", () => {
        expect(clearStaleLock(dir, join(root, "none"))).toBeUndefined();
        expect(locked()).toBe(true);
    });

    it("does nothing without a lock", () => {
        expect(clearStaleLock(join(root, "missing"), proc)).toBeUndefined();
    });
});
