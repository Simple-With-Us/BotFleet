// Sending into a conversation that is only being viewed while the bot works
// (BF-2726): the remainder of Slice 0 in
// docs/plans/2026-10-31-unified-conversation-and-context-policy.md.  Viewing
// is passive, and the task switch an ordinary send relies on is busy-gated on
// the server, so the choice of route is what decides whether a message written
// into a viewed conversation is queued on it or refused.
import { describe, expect, it } from "vitest";

import { sendRouteFor } from "./store";

describe("the route a composer send takes", () => {
  const idle = { threadId: "thread-a", busy: false };
  const working = { threadId: "thread-a", busy: true };

  it("queues on the per-context route while the bot works and another conversation is on screen", () => {
    expect(sendRouteFor(working, "thread-b")).toBe("per-context");
  });

  it("still switches the task first when the bot is idle", () => {
    expect(sendRouteFor(idle, "thread-b")).toBe("switch-then-send");
  });

  it("stays the ordinary send for the active conversation, busy or not", () => {
    expect(sendRouteFor(working, "thread-a")).toBe("active");
    expect(sendRouteFor(idle, "thread-a")).toBe("active");
  });

  it("stays the ordinary send when nothing is pinned or the bot is gone", () => {
    expect(sendRouteFor(working, null)).toBe("active");
    expect(sendRouteFor(undefined, "thread-b")).toBe("active");
  });

  it("treats a bot with no busy flag as idle", () => {
    expect(sendRouteFor({ threadId: "thread-a" }, "thread-b")).toBe("switch-then-send");
  });
});
