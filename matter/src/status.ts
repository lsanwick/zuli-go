// Local status endpoint, read by zuliserver (GET /api/matter) so the web
// app can show the pairing code. Bind it to loopback: it carries the setup
// passcode.

import { createServer, type Server } from "node:http";

/** GET /status document. Keep in sync with MatterStatus in api/openapi.yaml. */
export interface BridgeStatus {
    name: string;
    commissioned: boolean;
    /** Controllers (fabrics) the bridge is commissioned to. */
    fabrics: number;
    /** "1234-567-8901" */
    manual_code: string;
    /** "MT:..." payload of the setup QR code */
    qr_payload: string;
    plugs: number;
    vendor_id: number;
    product_id: number;
}

/** Groups an 11-digit manual pairing code as 4-3-4 (21-digit codes 4-3-4-4-3-3). */
export function formatManualCode(code: string): string {
    const d = code.replace(/\D/g, "");
    const groups = d.length === 21 ? [4, 3, 4, 4, 3, 3] : d.length === 11 ? [4, 3, 4] : null;
    if (!groups) return code;
    const out: string[] = [];
    let i = 0;
    for (const n of groups) {
        out.push(d.slice(i, i + n));
        i += n;
    }
    return out.join("-");
}

/** Parses "host:port" (or ":port", loopback) for the status listener. */
export function parseListen(addr: string): { host: string; port: number } {
    const i = addr.lastIndexOf(":");
    const host = i <= 0 ? "127.0.0.1" : addr.slice(0, i).replace(/^\[|\]$/g, "");
    const port = Number(i < 0 ? addr : addr.slice(i + 1));
    if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error(`bad listen address ${addr}`);
    return { host, port };
}

export function serveStatus(addr: string, status: () => BridgeStatus): Server {
    const { host, port } = parseListen(addr);
    const srv = createServer((req, res) => {
        if (req.method !== "GET" || req.url !== "/status") {
            res.writeHead(404).end();
            return;
        }
        res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
        res.end(JSON.stringify(status()));
    });
    srv.on("error", e => console.error(`zuli-matter: status endpoint ${addr}: ${e.message}`));
    srv.listen(port, host);
    return srv;
}
