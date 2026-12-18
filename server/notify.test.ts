// What is worth interrupting someone for. The policy is small, so the
// tests are mostly about the cases where the answer is "stay quiet".
import { describe, expect, it } from "vitest";

import { buildNotification, summarize } from "./notify.ts";

const bot = { id: "bot-1", name: "Scout", threadId: "thread-1" };

describe("buildNotification", () => {
  it("names the bot and carries the detail, per kind", () => {
    expect(buildNotification("approval", bot, "thread-1", "rm -rf ./build")).toMatchObject({
      kind: "approval",
      botId: "bot-1",
      threadId: "thread-1",
      title: "Scout needs approval",
      body: "rm -rf ./build",
    });
    expect(buildNotification("question", bot, "thread-1", "which branch?")?.title).toBe("Scout has a question");
    expect(buildNotification("done", bot, "thread-1", "pushed the branch")?.title).toBe("Scout finished");
    expect(buildNotification("routine-failed", bot, "thread-1", "boom")?.title).toBe("Scout's routine failed");
  });

  it("masks a credential in the body before it is clipped and pushed", () => {
    // assembled at runtime so no token-shaped literal sits in the source
    const key = ["sk-test", "-TESTONLY-", "0123456789abcdef0123456789abcdef"].join("");
    const finished = buildNotification("done", bot, "thread-1", `Rotated it. The new key is ${key} and it works.`);
    expect(finished?.body).not.toContain(key);
    expect(finished?.body).not.toContain("TESTONLY");
    expect(finished?.body).toContain("Rotated it.");
    // a key long enough to be cut by the clip is still masked first
    const long = buildNotification("done", bot, "thread-1", `${"x".repeat(120)} ${key}`);
    expect(long?.body).not.toContain("TESTONLY");
  });

  it("stays silent for a bot whose notifications are off", () => {
    const quiet = { ...bot, notifications: false };
    for (const kind of ["approval", "question", "done", "routine-failed"] as const) {
      expect(buildNotification(kind, quiet, "thread-1", "anything")).toBeNull();
    }
    // absent means "not turned off" — older bot records predate the flag
    expect(buildNotification("approval", { ...bot, notifications: undefined }, "thread-1", "x")).not.toBeNull();
    expect(buildNotification("approval", { ...bot, notifications: true }, "thread-1", "x")).not.toBeNull();
  });

  it("does not buzz for a finish with nothing to say", () => {
    expect(buildNotification("done", bot, "thread-1", "   ")).toBeNull();
    expect(buildNotification("done", bot, "thread-1", "")).toBeNull();
    // ...but a blocked bot is worth knowing about even with a thin summary
    expect(buildNotification("approval", bot, "thread-1", "")).not.toBeNull();
  });

  it("uses the thread it was raised on, not the bot's current one", () => {
    // a routine runs a bot in a detached task; the notification has to open
    // that conversation, not whatever the bot happens to be showing
    expect(buildNotification("done", bot, "other-thread", "done")?.threadId).toBe("other-thread");
  });

  it("carries the bot's avatar when one is given", () => {
    const avatarUrl = "/api/attachments/123e4567-e89b-12d3-a456-426614174000.webp";
    const frame = buildNotification("done", bot, "thread-1", "pushed the branch", { avatarUrl });
    expect(frame).toMatchObject({ botId: "bot-1", body: "pushed the branch", avatarUrl });

    // no profile image → the frame stays exactly as before
    expect(buildNotification("done", bot, "thread-1", "pushed")?.avatarUrl).toBeUndefined();
  });

  it("carries the request identity on the two kinds where one is waiting", () => {
    const extra = { requestId: "req-7", tool: "Bash" };
    for (const kind of ["approval", "question"] as const) {
      expect(buildNotification(kind, bot, "thread-1", "rm -rf ./build", extra)).toMatchObject({
        kind,
        requestId: "req-7",
        tool: "Bash",
      });
    }
  });

  it("refuses to put a request id on a frame where nothing is waiting", () => {
    // A `done` frame carrying a request id would invite a client to answer
    // a request that is already settled — so the builder drops it rather
    // than trusting every call site never to pass one.
    for (const kind of ["done", "routine-failed", "takeover"] as const) {
      const frame = buildNotification(kind, bot, "thread-1", "finished", { requestId: "req-7", tool: "Bash" });
      expect(frame?.requestId).toBeUndefined();
      expect(frame?.tool).toBeUndefined();
    }
  });

  it("leaves both fields absent for an older caller that passes neither", () => {
    // The phone falls back to resolving the thread's pending card when the
    // id is absent, so "absent" has to stay a real, reachable shape.
    const frame = buildNotification("approval", bot, "thread-1", "rm -rf ./build");
    expect(frame?.requestId).toBeUndefined();
    expect(frame?.tool).toBeUndefined();
    expect(Object.hasOwn(frame ?? {}, "requestId")).toBe(false);
  });

  it("advertises typed replies only for an exact text question", () => {
    const exact = { requestId: "request", messageId: "card", isPermission: false, textReply: true } as const;
    expect(buildNotification("question", bot, "thread-1", "Which branch?", exact)).toMatchObject({
      requestId: "request", messageId: "card", textReply: true,
    });
    const preset = buildNotification("question", bot, "thread-1", "Choose a branch", { ...exact, textReply: undefined });
    expect(preset?.messageId).toBe("card");
    expect(preset).not.toHaveProperty("textReply");
    expect(buildNotification("question", bot, "thread-1", "Which branch?", {
      ...exact, requestId: "é".repeat(257),
    })).not.toHaveProperty("textReply");
    for (const [kind, extra] of [
      ["question", { ...exact, requestId: " " }],
      ["question", { ...exact, messageId: undefined }],
      ["question", { ...exact, isPermission: true }],
      ["approval", exact],
      ["done", exact],
    ] as const) {
      const frame = buildNotification(kind, bot, "thread-1", "Which branch?", extra);
      expect(frame).not.toHaveProperty("messageId");
      expect(frame).not.toHaveProperty("textReply");
    }
  });

  // A phone that starts this ask as a Live Activity has no transcript open,
  // so these three fields are the only thing it has to draw the card and to
  // offer the card's real verbs from.  Getting them wrong means showing
  // "Deny" where the card said "Reject", or answering a free-text question
  // as if it were a permission decision.
  describe("what a Live Activity needs to draw itself", () => {
    it("carries the card's own choices on a blocking frame", () => {
      const frame = buildNotification("approval", bot, "thread-1", "rm -rf ./build", {
        requestId: "req-7",
        tool: "Bash",
        options: ["Allow", "Always allow", "Deny"],
        isPermission: true,
      });
      expect(frame?.options).toEqual(["Allow", "Always allow", "Deny"]);
      expect(frame?.isPermission).toBe(true);
    });

    it("distinguishes a free-text question from a permission decision", () => {
      const question = buildNotification("question", bot, "thread-1", "which branch?", {
        requestId: "req-8",
        options: ["main", "release"],
        isPermission: false,
      });
      expect(question?.isPermission).toBe(false);
      expect(question?.options).toEqual(["main", "release"]);
    });

    it("withholds the choices where nothing is waiting, like the request id", () => {
      // A `done` frame advertising options invites a client to offer buttons
      // on a thread whose card is already settled.
      for (const kind of ["done", "routine-failed", "takeover"] as const) {
        const frame = buildNotification(kind, bot, "thread-1", "finished", {
          options: ["Allow", "Deny"],
          isPermission: true,
        });
        expect(frame?.options).toBeUndefined();
        expect(frame?.isPermission).toBeUndefined();
      }
    });

    it("carries the bot's colour so the card is drawn in that bot's own face", () => {
      const coloured = { ...bot, color: "coral" };
      expect(buildNotification("approval", coloured, "thread-1", "x")?.color).toBe("coral");
      // absent for an older record, and that must stay a reachable shape
      const frame = buildNotification("approval", bot, "thread-1", "x");
      expect(frame?.color).toBeUndefined();
      expect(Object.hasOwn(frame ?? {}, "color")).toBe(false);
    });
  });
});

describe("summarize", () => {
  it("flattens a model's answer into one lock-screen line", () => {
    expect(summarize("line one\n\nline two")).toBe("line one line two");
    expect(summarize("before\n```js\nconst x = 1;\n```\nafter")).toBe("before after");
    expect(summarize("   padded   ")).toBe("padded");
  });

  it("clamps long text with an ellipsis", () => {
    const long = summarize("x".repeat(400));
    expect(long).toHaveLength(140);
    expect(long.endsWith("…")).toBe(true);
    expect(summarize("short")).toBe("short");
  });

  it("decodes HTML entities and &nbsp; sentence gap tokens", () => {
    expect(summarize("Sentence one.&nbsp; Sentence two.")).toBe("Sentence one. Sentence two.");
    expect(summarize("Tom &amp; Jerry &lt;friends&gt;")).toBe("Tom & Jerry <friends>");
    expect(summarize("Double&#160;gap and &#xA0;hex")).toBe("Double gap and hex");
    expect(summarize("say &quot;hello&#39;s&quot;")).toBe('say "hello\'s"');
    expect(summarize("use `run_command` here")).toBe("use run_command here");
  });
});
