// Clears a storage lock that an unclean shutdown (power loss) left behind.
//
// matter.js locks its storage directory with matter.lock and matter.pid, and
// takes a lock for stale only when no process answers to that PID. After a
// reboot the PID often belongs to something else, or to a mere thread of it,
// since kill(tid, 0) succeeds on Linux. The bridge would then refuse to start
// until someone deletes the files.

import { existsSync, readFileSync, unlinkSync } from "node:fs";
import { basename, join } from "node:path";

/**
 * Whether pid is a running bridge, going by /proc. Undefined when that can't
 * be told (no /proc, or the process can't be read).
 */
export function isBridgeProcess(pid: number, proc = "/proc"): boolean | undefined {
    if (!existsSync(join(proc, "self", "status"))) return undefined;
    try {
        const status = readFileSync(join(proc, String(pid), "status"), "utf8");
        if (Number(/^Tgid:\s*(\d+)/m.exec(status)?.[1]) !== pid) return false; // a thread
        const args = readFileSync(join(proc, String(pid), "cmdline"), "utf8").split("\0");
        return args.slice(1).some(a => basename(a) === "main.js");
    } catch (e) {
        return (e as NodeJS.ErrnoException).code === "ENOENT" ? false : undefined;
    }
}

/**
 * Removes the lock files in dir if the process they name is not a bridge.
 * Returns that PID if it did. Leaves the lock alone when in doubt; matter.js
 * then decides.
 */
export function clearStaleLock(dir: string, proc = "/proc"): number | undefined {
    const pidPath = join(dir, "matter.pid");
    let pid;
    try {
        pid = parseInt(readFileSync(pidPath, "utf8"), 10);
    } catch {
        return undefined; // no lock, or one that matter.js clears itself
    }
    if (!(pid > 0) || pid === process.pid || isBridgeProcess(pid, proc) !== false) return undefined;
    for (const path of [pidPath, join(dir, "matter.lock")]) {
        try {
            unlinkSync(path);
        } catch (e) {
            if ((e as NodeJS.ErrnoException).code !== "ENOENT") throw e;
        }
    }
    return pid;
}
