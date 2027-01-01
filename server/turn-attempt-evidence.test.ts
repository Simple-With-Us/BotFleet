import { describe, expect, it, vi } from "vitest";

import { FallbackAttemptReceipt, runningLocalVm, turnAttemptError, turnAttemptLocation } from "./turn-attempt-evidence.ts";

describe("turn attempt location", () => {
  const image = `sha256:${"a".repeat(64)}`;
  const guest = runningLocalVm("vm-guest", image);

  it.each([
    ["Muse Code", "museAgent"],
    ["Grok Build", "grokAgent"],
    ["DeepSeek Harness", "dshAgent"],
    ["Antigravity", "antigravityAgent"],
    ["Claude Code", "claudeAgent"],
    ["Codex", "codex"],
  ])("labels the %s CLI process and the VM computer separately", (_engine, driver) => {
    expect(turnAttemptLocation(driver, guest, "engine-host")).toBe(
      `Execution host: engine-host · Local VM computer: vm-guest · Running image: ${image}`,
    );
  });

  it("does not substitute a desktop label, mutable image tag, or host for unknown placement", () => {
    expect(turnAttemptLocation("boxAgent", runningLocalVm(undefined, "driver-0.20.0-v8"), "engine-host")).toBe(
      "Execution host: unknown · Local VM computer: unknown · Running image: unknown",
    );
  });

  it("redacts the full error before clipping either user-facing field", () => {
    const syntheticValue = "fixture-value".repeat(10);
    const location = "Execution host: unknown";
    const error = turnAttemptError(`spawn failed: api_key="${syntheticValue}"`, 40, location);
    expect(error.name).toContain("«redacted");
    expect(error.detail).toContain("«redacted");
    expect(error.detail).toContain(location);
    expect(JSON.stringify(error)).not.toContain("fixture-value");
  });
});

describe("fallback activity", () => {
  function fixture() {
    const update = vi.fn();
    const receipt = new FallbackAttemptReceipt({ name: "Fell over to next", kind: "notice" }, update);
    return { receipt, update };
  }

  it("stays pending through selection and clears only after a successful reply on the same turn", () => {
    const { receipt, update } = fixture();
    receipt.observeReply("child", "Unrelated answer");
    receipt.observeReply("fallback", "Actual answer");
    receipt.observeReply("another-turn", "Another unrelated answer");
    expect(update).not.toHaveBeenCalled();
    expect(receipt.succeeded).toBe(false);
    receipt.complete("fallback", true, "Execution host: host");
    expect(update).toHaveBeenCalledExactlyOnceWith({
      name: "Fell over to next", kind: "notice", ok: true, detail: "Execution host: host",
    });
    expect(receipt.succeeded).toBe(true);
  });

  it("cannot complete on output from a different turn, a blank reply, or a terminal failure", () => {
    const unmatched = fixture();
    unmatched.receipt.observeReply("earlier", "Reply from an earlier turn");
    unmatched.receipt.observeReply(undefined, "Reply without a turn ID");
    unmatched.receipt.observeReply("fallback", " ");
    unmatched.receipt.complete("fallback", true, "Execution host: unknown");
    expect(unmatched.update).toHaveBeenCalledWith(expect.objectContaining({ ok: false, detail: expect.stringContaining("No reply") }));

    const failure = fixture();
    failure.receipt.observeReply("fallback", "An error formatted like a reply");
    failure.receipt.complete("fallback", false, "Execution host: host");
    expect(failure.update).toHaveBeenCalledWith(expect.objectContaining({ ok: false }));
    failure.receipt.complete("fallback", true, "Execution host: host");
    expect(failure.update).toHaveBeenCalledTimes(1);
  });

  it("does not mistake a terminal event alone for a user-facing answer", () => {
    const { receipt, update } = fixture();
    receipt.complete("selection-only", true, "Execution host: host");
    expect(update).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      ok: false,
      detail: expect.stringContaining("No reply was returned"),
    }));
  });
});
