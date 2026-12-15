import { describe, expect, it } from "vitest";
import { SseParser } from "./sse.js";

describe("SseParser", () => {
    it("parses zuliserver state events and skips pings", () => {
        const p = new SseParser();
        const out = p.push('event: state\ndata: {"plugs":[]}\n\n: ping\n\nevent: state\ndata: {"a":1}\n\n');
        expect(out).toEqual([
            { event: "state", data: '{"plugs":[]}' },
            { event: "state", data: '{"a":1}' },
        ]);
    });

    it("handles events split across chunks", () => {
        const p = new SseParser();
        expect(p.push("event: sta")).toEqual([]);
        expect(p.push('te\ndata: {"x"')).toEqual([]);
        expect(p.push(":2}\n")).toEqual([]);
        expect(p.push("\n")).toEqual([{ event: "state", data: '{"x":2}' }]);
    });

    it("handles CRLF, including a CR at the chunk end", () => {
        const p = new SseParser();
        expect(p.push("data: a\r")).toEqual([]);
        expect(p.push("\n\r\n")).toEqual([{ event: "message", data: "a" }]);
    });

    it("joins multi-line data", () => {
        const p = new SseParser();
        expect(p.push("data: a\ndata: b\n\n")).toEqual([{ event: "message", data: "a\nb" }]);
    });
});
