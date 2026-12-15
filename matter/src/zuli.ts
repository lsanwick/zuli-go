// HTTP client for zuliserver's REST API. The bridge never touches BLE:
// zuliserver is the one BLE client, and everything goes through it.

import { SseParser } from "./sse.js";
import type { ZuliState } from "./mapping.js";

export class ZuliClient {
    constructor(readonly baseUrl: string) {}

    #url(path: string) {
        return new URL(path, this.baseUrl).toString();
    }

    async state(): Promise<ZuliState> {
        const res = await fetch(this.#url("/api/state"));
        if (!res.ok) throw new Error(`GET /api/state: ${res.status}`);
        return (await res.json()) as ZuliState;
    }

    async #post(path: string, body?: unknown): Promise<void> {
        const res = await fetch(this.#url(path), {
            method: "POST",
            headers: body === undefined ? undefined : { "Content-Type": "application/json" },
            body: body === undefined ? undefined : JSON.stringify(body),
        });
        if (!res.ok) {
            const text = (await res.text()).trim();
            throw new Error(`POST ${path}: ${res.status} ${text}`);
        }
    }

    power(key: string, on: boolean) {
        return this.#post(`/api/plugs/${encodeURIComponent(key)}/power`, { on });
    }

    connect(key: string) {
        return this.#post(`/api/plugs/${encodeURIComponent(key)}/connect`);
    }

    on(key: string, brightness: number) {
        return this.#post(`/api/plugs/${encodeURIComponent(key)}/on`, { brightness });
    }

    /**
     * Follows GET /api/events, calling onState with every State document,
     * and reconnects (with backoff) until signal aborts.
     */
    async follow(onState: (st: ZuliState) => void, signal: AbortSignal): Promise<void> {
        let delay = 1000;
        while (!signal.aborted) {
            try {
                const res = await fetch(this.#url("/api/events"), {
                    headers: { Accept: "text/event-stream" },
                    signal,
                });
                if (!res.ok || !res.body) throw new Error(`GET /api/events: ${res.status}`);
                delay = 1000;
                const parser = new SseParser();
                const decoder = new TextDecoder();
                for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
                    for (const ev of parser.push(decoder.decode(chunk, { stream: true }))) {
                        if (ev.event !== "state") continue;
                        try {
                            onState(JSON.parse(ev.data) as ZuliState);
                        } catch (e) {
                            console.error("zuli-matter: bad state event:", e);
                        }
                    }
                }
                throw new Error("event stream ended");
            } catch (e) {
                if (signal.aborted) return;
                console.error(`zuli-matter: ${(e as Error).message}; reconnecting in ${delay / 1000}s`);
                await new Promise(r => setTimeout(r, delay));
                delay = Math.min(delay * 2, 30_000);
            }
        }
    }
}
