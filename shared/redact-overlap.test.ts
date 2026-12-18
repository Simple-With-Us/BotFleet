import { describe, expect, it } from "vitest";

import { redactSecrets, redactSecretsForLog, redactSecretsInLogText, redactSecretsInText } from "./redact.ts";
import { describeResult } from "./tool-activity.ts";

const webhook = ["whsec", "onlyForUnitTests"].join("_");
const dottedValue = ["firstpart", webhook, "lastpart"].join(".");
const webhookWithSuffix = [webhook, "lastpart"].join(".");
const jwtHeader = ["eyJ", "fixtureJsonHeader"].join("");
// The JWT begins inside the service-token match and extends beyond it.
const crossingValue = ["st", "firstfixturesegmentvalue", jwtHeader, "fixtureBody", "signatureEnd"].join(".");
const mask = (value: string) => `«redacted ${value.length} chars»`;

const overlappingCases = [
  { name: "unquoted assignment", before: "password=", value: webhookWithSuffix, after: " status=ok" },
  { name: "quoted assignment", before: 'token="', value: dottedValue, after: '" status=ok' },
  { name: "unterminated assignment", before: 'token="', value: dottedValue, after: "" },
  { name: "bearer credential", before: "Bearer ", value: dottedValue, after: " status=ok" },
  { name: "crossing token shapes", before: "received ", value: crossingValue, after: " status=ok" },
];

describe("overlapping credential matches", () => {
  it.each(overlappingCases)("masks the original span once for $name", ({ before, value, after }) => {
    const expected = `${before}${mask(value)}${after}`;
    const redacted = redactSecretsInText(`${before}${value}${after}`);
    expect(redacted).toBe(expected);
    expect(redactSecretsInText(expected)).toBe(expected);
  });

  it("keeps independent masks, existing masks, and bearer placeholders stable", () => {
    const guide = "Send Bearer your-api-key in the header";
    const existing = "password=«redacted 31 chars»";
    const raw = `${guide}\n${existing}\ntoken=${dottedValue} status=ok\nreceived ${webhook}`;
    const expected = `${guide}\n${existing}\ntoken=${mask(dottedValue)} status=ok\nreceived ${mask(webhook)}`;
    expect(redactSecretsInText(raw)).toBe(expected);
    expect(redactSecretsInText(expected)).toBe(expected);
  });

  it("masks two shell-wrapped Basic credentials and preserves options between them", () => {
    const first = ["basic", "FixtureOne"].join("");
    const second = ["basic", "FixtureNumberTwo"].join("");
    const before = "curl -H 'Authorization: Basic ";
    const between = `' --silent -H "Proxy-Authorization: Basic `;
    const after = '" --output response.txt';
    const raw = `${before}${first}${between}${second}${after}`;
    const expected = `${before}${mask(first)}${between}${mask(second)}${after}`;
    expect(redactSecretsInText(raw)).toBe(expected);
    expect(redactSecretsInText(expected)).toBe(expected);
  });

  it.each(["'", '"'])("keeps command arguments after a header ending in an assignment and %s", (quote) => {
    const value = "username=fixture, password=";
    const tail = " --silent https://example.test";
    const command = (body: string) => `curl -H ${quote}Authorization: Digest ${body}${quote}${tail}`;
    const quoted = (body: string) => `Authorization: ${quote}Digest ${body}${quote}${tail}`;
    for (const wrap of [command, quoted]) {
      expect(redactSecretsInText(wrap(value))).toBe(wrap(mask(value)));
      expect(redactSecretsInText(wrap(value) + " token=" + quote + dottedValue)).toBe(
        wrap(mask(value)) + " token=" + quote + mask(dottedValue),
      );
    }
  });

  it("keeps all boundaries across a long command and resets quote tracking on a new line", () => {
    const value = "example".repeat(4);
    const header = (body: string) => ` -H "Authorization: Basic ${body}"`;
    const command = (body: string) => `curl${header(body).repeat(512)}\r\nnext${header(body)}`;
    expect(redactSecretsInText(command(value))).toBe(command(mask(value)));
  });

  it("uses the complete mask in structured data, logs, and tool result summaries", () => {
    const raw = `Bearer ${dottedValue} status=ok`;
    const expected = `Bearer ${mask(dottedValue)} status=ok`;
    const payload = { results: [{ message: raw }], count: 1 };
    const safePayload = { results: [{ message: expected }], count: 1 };
    expect(redactSecrets(payload)).toEqual(safePayload);
    expect(redactSecretsForLog(payload)).toEqual(safePayload);
    expect(describeResult([{ type: "text", text: raw }])).toBe(expected);
  });

  it("clips the mask when an overlapping match crosses the log limit", () => {
    const before = "received Bearer ";
    const raw = `${before}${dottedValue} status=ok`;
    const maxChars = before.length + 5;
    const redactedHead = `${before}${mask(dottedValue)}`.slice(0, maxChars);
    expect(redactSecretsInLogText(raw, maxChars)).toBe(
      `${redactedHead}[… ${raw.length - maxChars} characters elided from log]`,
    );
  });
});
