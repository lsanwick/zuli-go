import { describe, expect, it } from "vitest";
import { formatManualCode, parseListen } from "./status.js";

describe("formatManualCode", () => {
    it("groups 11 and 21 digit codes", () => {
        expect(formatManualCode("13727717515")).toBe("1372-771-7515");
        expect(formatManualCode("123456789012345678901")).toBe("1234-567-8901-2345-678-901");
        expect(formatManualCode("123")).toBe("123");
    });
});

describe("parseListen", () => {
    it("parses host:port, :port and IPv6", () => {
        expect(parseListen("127.0.0.1:5542")).toEqual({ host: "127.0.0.1", port: 5542 });
        expect(parseListen(":5542")).toEqual({ host: "127.0.0.1", port: 5542 });
        expect(parseListen("[::1]:5542")).toEqual({ host: "::1", port: 5542 });
        expect(() => parseListen("x:y")).toThrow();
    });
});
