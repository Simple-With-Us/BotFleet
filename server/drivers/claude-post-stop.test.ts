// Claude post-Stop accept tests (OMB #2318, BF-2092), run against the
// scripted fake CLI in server/testing/fake-claude-cli.ts.
//
// A message sent right after Stop used to be refused: Stop kills the CLI
// tree, but the thread's turn claim is only released when the close
// handler settles the turn, and the driver's send guard threw on the
// still-claimed thread in between.  The driver now marks a stopped turn
// as settling and lets a send that arrives in that window wait for the
// settle and run as the next turn.  A turn that is running and was NOT
// stopped still refuses a second send — that half is pinned here too.
import { chmodSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { ensureDirs } from "../config.ts";
import type { ProviderInstance } from "../contracts.ts";
import { resetCliLoginCache, setCliLoginVault } from "../cli-logins.ts";
import { recordEvents, type EventRecorder } from "../testing/events.ts";
import { removeTempDir } from "../testing/cleanup.ts";
import { ClaudeDriver } from "./claude.ts";

const FAKE_CLI = join(dirname(fileURLToPath(import.meta.url)), "..", "testing", "fake-claude-cli.ts");

describe("ClaudeDriver post-Stop accept (fake CLI)", () => {
  let instance: ProviderInstance;
  let recorder: EventRecorder;
  let scratch: string;

  const create = async () => {
    process.env.FAKE_CLAUDE_MODE = "hang";
    instance = await ClaudeDriver.create({
      instanceId: "claude-post-stop-test",
      displayName: "Claude Post-Stop Test",
      environment: {},
      enabled: true,
      config: {
        cli: FAKE_CLI,
        permissionMode: "acceptEdits",
      },
    });
    recorder = recordEvents(instance.adapter);
  };

  beforeEach(() => {
    ensureDirs();
    chmodSync(FAKE_CLI, 0o755);
    scratch = mkdtempSync(join(tmpdir(), "omb-claude-post-stop-"));
    // the fake's per-session running cost totals live with the test
    // scratch, the same way the main Claude driver suite keeps them
    process.env.FAKE_CLAUDE_COST_DIR = join(scratch, "costs");
  });

  afterEach(async () => {
    delete process.env.FAKE_CLAUDE_MODE;
    delete process.env.FAKE_CLAUDE_COST_DIR;
    delete process.env.FAKE_CLAUDE_STOP_SETTLE_WAIT_MS;
    setCliLoginVault(null);
    resetCliLoginCache();
    recorder?.stop();
    await instance?.dispose();
    await removeTempDir(scratch);
  });

  it("still rejects a second turn while one is in flight and was not stopped", async () => {
    await create();
    await instance.adapter.sendTurn({ threadId: "t-still-busy", text: "one" });
    await expect(instance.adapter.sendTurn({ threadId: "t-still-busy", text: "two" })).rejects.toThrow(/already running/);
    await instance.adapter.interruptTurn("t-still-busy");
    await recorder.until((e) => e.type === "turn.completed");
  });

  it("accepts a send that arrives while a stopped turn is settling, and runs it as the next turn", async () => {
    await create();
    const first = await instance.adapter.sendTurn({ threadId: "t-post-stop", text: "one" });
    await recorder.until((e) => e.type === "session.started");
    await instance.adapter.interruptTurn("t-post-stop");
    // No settle wait in the test: this send lands in the window between
    // the stop and the stopped turn's turn.completed, which is exactly
    // the send OMB #2318 says must be accepted, not refused.
    const second = await instance.adapter.sendTurn({ threadId: "t-post-stop", text: "two" });
    expect(second.turnId).not.toBe(first.turnId);
    // The stopped turn settles interrupted, and the accepted send is the
    // turn that runs next on the thread.
    const firstDone = recorder.events.find((e) => e.type === "turn.completed" && e.turnId === first.turnId);
    expect(firstDone).toMatchObject({ ok: false, stopReason: "interrupted" });
    await recorder.until((e) => e.type === "turn.started" && e.turnId === second.turnId);
    await instance.adapter.interruptTurn("t-post-stop");
    const secondDone = await recorder.until((e) => e.type === "turn.completed" && e.turnId === second.turnId);
    expect(secondDone).toMatchObject({ ok: false, stopReason: "interrupted" });
  });
});
