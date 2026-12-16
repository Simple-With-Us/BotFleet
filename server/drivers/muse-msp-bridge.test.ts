// The bridge's translation tables.
//
// A bridge fails in a specific way:  a mistranslated shape that type-checks and
// unit-tests clean, then produces a turn that looks empty, or an approval that
// never resolves, or a cost that is silently zero.  None of that is visible
// without a real engine, so the mapping itself is what gets pinned here.
//
// The two shape mismatches these exist to hold:
//
//   1. ACP `session/prompt` RESOLVES when the turn ends;  MSP `turn/start` only
//      reports that a turn was accepted.  So the prompt id is parked and
//      answered from `turn/completed`.
//   2. Approvals invert, and in the harder direction:  MSP's reply to
//      `approval/request` is a presentation receipt, and the decision travels
//      separately as `approval/decide` carrying the `requirementId` in force
//      when the human was asked.
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { describe, expect, it, vi } from "vitest";

import {
  childExitAction,
  permissionRequestId,
  consumeMspMessage,
  translateAcpToMsp,
  translateMspToAcp,
  translatePermissionAnswer,
} from "./muse-msp-bridge.ts";

const acpPrompt = (id: number | string, sessionId = "sess-1") => ({
  jsonrpc: "2.0",
  id,
  method: "session/prompt",
  params: { sessionId, prompt: [{ type: "text", text: "hello" }] },
});

describe("ACP to MSP", () => {
  it("turns session/new into session/start with a workspace root and its own id", () => {
    const [message] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: 7,
      method: "session/new",
      params: { cwd: "/tmp/project", mcpServers: [] },
    });
    expect(message.method).toBe("session/start");
    expect(message.params).toMatchObject({ workspaceRoot: "/tmp/project" });
    // `commandId` is REQUIRED by MSP and is its own correlation token — not the
    // ACP request id.
    expect(message.params?.commandId).toBeTruthy();
    // The id must NOT be the ACP id:  the two are different id spaces and a
    // collision silently attributes one call's answer to another.
    expect(message.id).not.toBe(7);
  });

  it("carries MCP servers into session/start config", () => {
    const [message] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: 8,
      method: "session/new",
      params: { cwd: "/tmp/project", mcpServers: [{ name: "composio", command: "node" }] },
    });
    expect(message.params?.config?.mcpServers).toHaveLength(1);
  });

  it("maps session/load to session/resume", () => {
    const [message] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: 9,
      method: "session/load",
      params: { sessionId: "sess-7", cwd: "/tmp/p", mcpServers: [] },
    });
    expect(message.method).toBe("session/resume");
    expect(message.params?.sessionId).toBe("sess-7");
  });

  it("flattens the ACP prompt block list into MSP input", () => {
    const [message] = translateAcpToMsp(acpPrompt(10));
    expect(message.method).toBe("turn/start");
    expect(message.params?.input).toBe("hello");
    expect(message.params?.sessionId).toBe("sess-1");
    translateMspToAcp({ jsonrpc: "2.0", method: "turn/completed",
      params: { sessionId: "sess-1", terminal: "completed" } });
  });

  it("never leaves an unimplemented ACP request hanging", () => {
    // An unanswered ACP request is a BotFleet turn that waits forever, so the
    // default must be an error, not silence.
    const [message] = translateAcpToMsp({ jsonrpc: "2.0", id: 11, method: "session/fork", params: {} });
    expect(message.id).toBe(11);
    expect(message.error?.code).toBe(-32601);
  });

  it("maps model and effort config options onto MSP's dedicated methods", () => {
    // This is the reason the bridge is worth building:  the community adapter
    // has no `model` config option, which is why the driver could not switch
    // models and why the picker could only name one.
    const [model] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: null,
      method: "session/set_config_option",
      params: { sessionId: "s1", category: "model", configId: "model", value: "muse-spark-1.3" },
    });
    expect(model.method).toBe("session/setModel");
    expect(model.params?.modelId).toBe("muse-spark-1.3");

    const [effort] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: null,
      method: "session/set_config_option",
      params: { sessionId: "s1", category: "thought_level", configId: "thinkingEffort", value: "high" },
    });
    expect(effort.method).toBe("session/setReasoningEffort");
    expect(effort.params?.effort).toBe("high");
  });

  it("ignores an ACP config option it cannot honour", () => {
    expect(
      translateAcpToMsp({
        jsonrpc: "2.0",
        id: null,
        method: "session/set_config_option",
        params: { sessionId: "s1", category: "mystery", value: "x" },
      }),
    ).toEqual([]);
  });
});

describe("MSP to ACP", () => {
  it("answers the parked prompt on turn/completed, not on turn/start", () => {
    // The mismatch that would make every turn look instantly empty if wrong.
    translateAcpToMsp(acpPrompt(20));
    const [completed] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "turn/completed",
      params: { sessionId: "sess-1", turnId: "t1", terminal: "completed", error: null },
    });
    expect(completed.id).toBe(20);
    expect(completed.result?.stopReason).toBe("end_turn");
  });

  it("answers once, and reports a refused turn as a refusal", () => {
    translateAcpToMsp(acpPrompt(21));
    const [first] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "turn/completed",
      params: { sessionId: "s", turnId: "t", terminal: "failed", error: { code: 1, message: "boom" } },
    });
    expect(first.result?.stopReason).toBe("refusal");
    // A second terminal event must not answer a prompt nobody is holding.
    expect(
      translateMspToAcp({ jsonrpc: "2.0", method: "turn/completed", params: { sessionId: "s", terminal: "completed" } }),
    ).toEqual([]);
  });

  it("rejects a second prompt without orphaning or cancelling the first", () => {
    translateAcpToMsp(acpPrompt(901));
    const [rejected] = translateAcpToMsp(acpPrompt(902));
    expect(rejected.id).toBe(902);
    expect(rejected.error?.code).toBe(-32600);
    expect(rejected.method).toBeUndefined();
    const [completed] = translateMspToAcp({ jsonrpc: "2.0", method: "turn/completed",
      params: { sessionId: "sess-1", terminal: "completed" } });
    expect(completed.id).toBe(901);
    expect(completed.result?.stopReason).toBe("end_turn");
  });

  it.each([
    ["cancelled", "cancelled"],
    ["failed", "refusal"],
  ] as const)("maps MSP %s without an error object to ACP %s", (terminal, stopReason) => {
    translateAcpToMsp(acpPrompt(903));
    const [completed] = translateMspToAcp({ jsonrpc: "2.0", method: "turn/completed",
      params: { sessionId: "sess-1", terminal } });
    expect(completed.id).toBe(903);
    expect(completed.result?.stopReason).toBe(stopReason);
  });

  it("maps an item/delta onto an assistant or reasoning chunk by field", () => {
    const [text] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "item/delta",
      params: { sessionId: "sess-1", itemId: "i1", field: "text", delta: "hi" },
    });
    expect(text.params?.update?.sessionUpdate).toBe("agent_message_chunk");
    expect(text.params?.update && "content" in text.params.update ? text.params.update.content.text : "").toBe("hi");

    const [thought] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "item/delta",
      params: { sessionId: "sess-1", itemId: "i1", field: "thinking", delta: "hmm" },
    });
    expect(thought.params?.update?.sessionUpdate).toBe("agent_thought_chunk");
  });

  it("announces a tool call and asks for permission, both with allow and reject options", () => {
    const [update, request] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "sess-1",
        approvalId: "ap-1",
        currentRequirementId: "req-1",
        itemId: "it-1",
        rawArgs: { command: "rm -rf /tmp/x" },
        toolName: "shell",
        subject: "run a shell command",
        availableChoices: [{ id: "allow" }, { id: "deny" }],
      },
    });
    expect(update?.params?.update?.sessionUpdate).toBe("tool_call");
    expect(request.method).toBe("session/request_permission");
    expect(request.params?.options?.map((option) => option.kind)).toEqual(["allow_once", "reject_once"]);
  });

  it.each(["ap#segment", "ap#1", "ap#0", "ap#01", "ap%23#2", "ap#part#3", "ap-é#4"])(
    "round-trips opaque approval id %s through initial and re-asked wire ids",
    (approvalId) => {
      const [, initial] = translateMspToAcp({
        jsonrpc: "2.0", method: "approval/request",
        params: { sessionId: "s", approvalId, currentRequirementId: "req-1", availableChoices: [{ id: "allow" }] },
      });
      expect(initial.id).toBe(`perm-${encodeURIComponent(approvalId)}`);
      expect(permissionRequestId(initial.id)).toBe(approvalId);
      translateMspToAcp({
        jsonrpc: "2.0", method: "approval/updated",
        params: { approvalId, currentRequirementId: "req-2", availableChoices: [{ id: "allow" }] },
      });
      const answer = (id: string | number | null | undefined) => ({
        jsonrpc: "2.0", id, result: { outcome: { outcome: "selected", optionId: "allow" } },
      });
      const reasked = translatePermissionAnswer(permissionRequestId(initial.id)!, answer(initial.id));
      expect(reasked.toMsp).toEqual([]);
      const nextId = reasked.toAcp[0]?.id;
      expect(nextId).toBe(`perm-${encodeURIComponent(approvalId)}#1`);
      expect(permissionRequestId(nextId)).toBe(approvalId);
      // A repeated old answer must not authorize the newly presented stage.
      expect(translatePermissionAnswer(approvalId, answer(initial.id))).toEqual({ toMsp: [], toAcp: [] });
      const decided = translatePermissionAnswer(permissionRequestId(nextId)!, answer(nextId));
      expect(decided.toMsp[0]?.params).toMatchObject({ approvalId, requirementId: "req-2", choiceId: "allow" });
      translateMspToAcp({ jsonrpc: "2.0", method: "approval/resolved", params: { approvalId } });
    },
  );

  it("keeps a numeric-ending bare id distinct from another approval's generation", () => {
    const ask = (approvalId: string) => translateMspToAcp({
      jsonrpc: "2.0", method: "approval/request",
      params: { sessionId: "s", approvalId, currentRequirementId: "req-1", availableChoices: [{ id: "allow" }] },
    })[1];
    const bare = ask("collision#1");
    const other = ask("collision");
    // Exercise the producer/parser round-trip without assuming an encoding.
    expect(permissionRequestId(bare.id)).toBe("collision#1");
    translateMspToAcp({
      jsonrpc: "2.0", method: "approval/updated",
      params: { approvalId: "collision", currentRequirementId: "req-2", availableChoices: [{ id: "allow" }] },
    });
    const answer = (id: string | number | null | undefined) => ({
      jsonrpc: "2.0", id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    const reasked = translatePermissionAnswer("collision", answer(other.id)).toAcp[0];
    expect(bare.id).not.toBe(reasked.id);
    expect(permissionRequestId(reasked.id)).toBe("collision");
    expect(translatePermissionAnswer(permissionRequestId(bare.id)!, answer(bare.id)).toMsp[0]?.params?.approvalId).toBe("collision#1");
    expect(translatePermissionAnswer("collision", answer(other.id))).toEqual({ toMsp: [], toAcp: [] });
    expect(translatePermissionAnswer("collision", answer(reasked.id)).toMsp[0]?.params?.requirementId).toBe("req-2");
    for (const approvalId of ["collision", "collision#1"]) {
      translateMspToAcp({ jsonrpc: "2.0", method: "approval/resolved", params: { approvalId } });
    }
  });

  it("rejects malformed or foreign permission wire ids", () => {
    for (const id of [null, undefined, 12, "bf-r1", "perm-ap#text", "perm-ap#0", "perm-ap#01", "perm-ap#-1", "perm-ap#1.5", "perm-ap%ZZ", "perm-ap%23#1#2"]) {
      expect(permissionRequestId(id)).toBeUndefined();
    }
    expect(permissionRequestId("perm-ap")).toBe("ap");
    expect(permissionRequestId("perm-ap#1")).toBe("ap");
    expect(permissionRequestId("perm-ap%231")).toBe("ap#1");
  });

  it("treats an approval refresh as new information rather than a new request", () => {
    // The multi-stage trap:  MSP REFRESHES a pending approval instead of
    // re-issuing `approval/request`, so a client waiting for a fresh request
    // per stage hangs forever.  The notification itself must not re-ask.
    const [, request] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-2",
        currentRequirementId: "req-1",
        itemId: "it",
        rawArgs: {},
        availableChoices: [{ id: "allow" }],
      },
    });
    expect(request.method).toBe("session/request_permission");

    const refreshed = translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/updated",
      params: { sessionId: "s", approvalId: "ap-2", currentRequirementId: "req-2", availableChoices: [{ id: "allow" }, { id: "allow_always" }] },
    });
    expect(refreshed).toEqual([]);
  });

  it("refuses to decide a requirement the human was not shown", () => {
    // The human was asked under req-1.  MSP then advanced the stage.  Their
    // answer must not be forwarded as approval/decide for req-2.
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-stale",
        currentRequirementId: "req-1",
        itemId: "it",
        rawArgs: {},
        toolName: "shell",
        availableChoices: [{ id: "allow" }, { id: "deny" }],
      },
    });
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/updated",
      params: {
        sessionId: "s",
        approvalId: "ap-stale",
        currentRequirementId: "req-2",
        availableChoices: [{ id: "allow" }, { id: "allow_always" }, { id: "deny" }],
      },
    });
    const first = translatePermissionAnswer("ap-stale", {
      jsonrpc: "2.0",
      id: "perm-ap-stale",
      result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(first.toMsp).toEqual([]);
    expect(first.toAcp[0]?.method).toBe("session/request_permission");
    expect(first.toAcp[0]?.id).toBe("perm-ap-stale#1");

    const second = translatePermissionAnswer("ap-stale", {
      jsonrpc: "2.0",
      id: "perm-ap-stale#1",
      result: { outcome: { outcome: "selected", optionId: "allow-always" } },
    });
    expect(second.toAcp).toEqual([]);
    expect(second.toMsp[0]?.method).toBe("approval/decide");
    expect(second.toMsp[0]?.params?.requirementId).toBe("req-2");
    expect(second.toMsp[0]?.params?.choiceId).toBe("allow_always");
  });

  it("keeps an object requirement id and will not satisfy the next stage with it", () => {
    const presented = { approvalId: "ap-obj", sourceIndex: 0 };
    const advanced = { approvalId: "ap-obj", sourceIndex: 1 };
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-obj",
        currentRequirementId: presented,
        itemId: "it",
        rawArgs: {},
        toolName: "shell",
        availableChoices: [
          { choiceId: "allow_once", decision: "approved", scope: "once" },
          { choiceId: "deny", decision: "denied", scope: "once" },
        ],
      },
    });
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/updated",
      params: {
        sessionId: "s",
        approvalId: "ap-obj",
        currentRequirementId: advanced,
        availableChoices: [
          { choiceId: "allow_once", decision: "approved", scope: "once" },
          { choiceId: "deny", decision: "denied", scope: "once" },
        ],
      },
    });
    const stale = translatePermissionAnswer("ap-obj", {
      jsonrpc: "2.0",
      id: "perm-ap-obj",
      result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(stale.toMsp).toEqual([]);
    const decided = translatePermissionAnswer("ap-obj", {
      jsonrpc: "2.0",
      id: "perm-ap-obj#1",
      result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(decided.toMsp[0]?.params?.requirementId).toEqual(advanced);
    expect(decided.toMsp[0]?.params?.choiceId).toBe("allow_once");
  });

  it("maps the human's option onto the server's choice id", () => {
    const choices = [
      { choiceId: "allow_once", decision: "approved", scope: "once", label: "Allow once" },
      { choiceId: "allow_session", decision: "approvedForSession", scope: "session", label: "Always" },
      { choiceId: "opaque-rule", decision: "approvedPolicyAmendment", scope: "localPersistent", label: "Remember" },
      { choiceId: "deny", decision: "denied", scope: "once", label: "Deny" },
    ];
    const ask = (approvalId: string) => {
      translateMspToAcp({
        jsonrpc: "2.0",
        method: "approval/request",
        params: {
          sessionId: "s",
          approvalId,
          currentRequirementId: "req-1",
          itemId: "it",
          rawArgs: {},
          toolName: "shell",
          availableChoices: choices,
        },
      });
    };
    const answer = (approvalId: string, optionId: string) =>
      translatePermissionAnswer(approvalId, {
        jsonrpc: "2.0",
        id: `perm-${approvalId}`,
        result: { outcome: { outcome: "selected", optionId } },
      });

    ask("ap-once");
    expect(answer("ap-once", "allow").toMsp[0]?.params?.choiceId).toBe("allow_once");
    ask("ap-session");
    expect(answer("ap-session", "allow-session").toMsp[0]?.params?.choiceId).toBe("allow_session");
    ask("ap-always");
    expect(answer("ap-always", "allow-always").toMsp[0]?.params?.choiceId).toBe("opaque-rule");
    ask("ap-deny");
    expect(answer("ap-deny", "reject").toMsp[0]?.params?.choiceId).toBe("deny");
  });

  it("does not advertise or emulate a one-time decision on a standing-only grant menu", () => {
    const approvalId = "standing-only";
    const [, request] = translateMspToAcp({
      jsonrpc: "2.0", method: "approval/request",
      params: {
        sessionId: "sess-standing", approvalId,
        currentRequirementId: { approvalId, sourceIndex: 0 },
        availableChoices: [
          { choiceId: "opaque-session", decision: "approvedForSession", scope: "session", label: "Allow once" },
          { choiceId: "opaque-refusal", decision: "denied", scope: "once", label: "Decline" },
        ],
      },
    });
    expect(request.params?.options).toEqual([
      { optionId: "allow-session", name: "Allow for this session", kind: "allow_always" },
      { optionId: "reject", name: "Reject", kind: "reject_once" },
    ]);
    const effect = translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(effect.toMsp).toHaveLength(1);
    expect(effect.toMsp[0]).toMatchObject({
      method: "approval/decide", params: { approvalId, choiceId: "opaque-refusal", feedback: "declined" },
    });
  });

  it.each([
    ["null entry", null],
    ["primitive entry", "reject"],
    ["missing ID", { decision: "denied" }],
    ["numeric ID", { choiceId: 7, decision: "denied" }],
    ["non-string decision", { choiceId: "other", decision: { kind: "denied" } }],
    ["null scope", { choiceId: "other", decision: "approved", scope: null }],
    ["conflicting aliases", { choiceId: "other", id: "deny", decision: "denied" }],
    ["conflicting scope", { choiceId: "other", decision: "approved", scope: "session" }],
    ["duplicate ID", { id: "server-allow", decision: "denied" }],
  ] as const)("cancels the full menu when a valid Allow is mixed with a %s", (title, invalid) => {
    const approvalId = `invalid-${title}`;
    const [, request] = translateMspToAcp({
      method: "approval/request",
      params: {
        sessionId: "affected-session", turnId: "affected-turn", approvalId, currentRequirementId: "current",
        availableChoices: [{ choiceId: "server-allow", decision: "approved", scope: "once" }, invalid],
      },
    });
    expect(request.params?.options).toEqual([]);
    // The empty presentation tells ACP to cancel. A selected outcome must
    // still be unable to authorize even if received for the empty menu.
    const effect = translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(effect.toMsp).toHaveLength(1);
    expect(effect.toMsp[0]).toMatchObject({
      method: "turn/cancel", params: { sessionId: "affected-session", turnId: "affected-turn" },
    });
    expect(effect.receiptAfterWrite).toBeUndefined();
  });

  it("accepts real choice metadata and does not infer a verdict from an unfamiliar decision", () => {
    const approvalId = "sdk-choice-metadata";
    const [, request] = translateMspToAcp({
      method: "approval/request",
      params: {
        sessionId: "s", approvalId, currentRequirementId: "r",
        availableChoices: [
          { choiceId: "opaque-allow", decision: "approved", scope: "once", label: "Allow", acceptsFeedback: true },
          { choiceId: "opaque-unsup", decision: "deniedPolicyAmendment", scope: "localPersistent", label: "Never Allow", rulePreview: "fixture" },
        ],
      },
    });
    expect(request.params?.options).toEqual([{ optionId: "allow", name: "Allow once", kind: "allow_once" }]);
    const [decision] = translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    }).toMsp;
    expect(decision?.params?.choiceId).toBe("opaque-allow");
  });

  it.each([
    ["missing menu", [], "allow"],
    ["description only", [{ choiceId: "opaque", label: "Allow once" }], "allow"],
    ["conflicting scope", [{ choiceId: "opaque", decision: "approved", scope: "session" }], "allow"],
    ["legacy standing ID", [{ choiceId: "allow_always", decision: "approved", scope: "once" }], "allow"],
    ["two one-time options", [
      { choiceId: "opaque1", decision: "approved", scope: "once" },
      { choiceId: "opaque2", decision: "approved", scope: "once" },
    ], "allow"],
    ["shared choice ID", [
      { choiceId: "shared", decision: "approved", scope: "once" },
      { choiceId: "shared", decision: "approvedForSession", scope: "session" },
    ], "allow"],
    ["unknown ACP option", [{ choiceId: "allow_once" }], "allow-unknown"],
    ["missing ACP option", [{ choiceId: "allow_once" }], undefined],
  ] as const)("cancels the exact MSP turn without a grant for %s", (title, availableChoices, optionId) => {
    const approvalId = title;
    const [, request] = translateMspToAcp({
      jsonrpc: "2.0", method: "approval/request",
      params: { sessionId: "affected-session", approvalId, currentRequirementId: "current", availableChoices: [...availableChoices] },
    });
    const answer = { id: request.id, result: { outcome: { outcome: "selected", optionId } } };
    const effect = translatePermissionAnswer(approvalId, answer);
    expect(effect.toMsp).toHaveLength(1);
    expect(effect.toMsp[0]).toMatchObject({ method: "turn/cancel", params: { sessionId: "affected-session" } });
    expect(translatePermissionAnswer(approvalId, answer)).toEqual({ toMsp: [], toAcp: [] });
    const [closed] = translateMspToAcp({ method: "approval/resolved", params: { approvalId, sessionId: "affected-session" } });
    expect(closed.params?.update).toMatchObject({ sessionUpdate: "tool_call_update", status: "failed" });
  });

  it("does not substitute a different one-time choice after the menu refreshes", () => {
    const approvalId = "changed-menu";
    const [, request] = translateMspToAcp({
      method: "approval/request",
      params: {
        sessionId: "s", approvalId, currentRequirementId: "same-stage",
        availableChoices: [{ choiceId: "first", decision: "approved", scope: "once" }],
      },
    });
    translateMspToAcp({
      method: "approval/updated",
      params: {
        approvalId, currentRequirementId: "same-stage",
        availableChoices: [{ choiceId: "replacement", decision: "approved", scope: "once" }],
      },
    });
    expect(translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    }).toMsp[0]?.method).toBe("turn/cancel");
  });

  it("does not reuse old choices on a refreshed requirement that has no menu", () => {
    const approvalId = "stage-without-choices";
    const [, request] = translateMspToAcp({
      method: "approval/request",
      params: {
        sessionId: "s", approvalId, currentRequirementId: "old-stage",
        availableChoices: [{ choiceId: "allow_once" }],
      },
    });
    translateMspToAcp({ method: "approval/updated", params: { approvalId, currentRequirementId: "new-stage" } });
    translateMspToAcp({
      method: "approval/updated",
      params: { approvalId, currentRequirementId: "old-stage", availableChoices: [{ choiceId: "allow_once" }] },
    });
    const first = translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(first.toMsp).toEqual([]);
    expect(first.toAcp[0]?.params?.options).toEqual([]);
    expect(translatePermissionAnswer(approvalId, {
      id: first.toAcp[0]?.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    }).toMsp[0]?.method).toBe("turn/cancel");
  });

  it("fails the original ACP prompt when no MSP session identifies the approval", () => {
    const approvalId = "missing-session";
    translateAcpToMsp(acpPrompt("prompt-without-session", ""));
    const [, request] = translateMspToAcp({
      method: "approval/request",
      params: {
        sessionId: "", approvalId, currentRequirementId: "stage",
        availableChoices: [{ choiceId: "allow_once" }],
      },
    });
    const effect = translatePermissionAnswer(approvalId, {
      id: request.id, result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(effect.toMsp).toEqual([]);
    expect(effect.toAcp).toEqual([{
      jsonrpc: "2.0", id: "prompt-without-session",
      error: { code: -32603, message: "Muse approval has no session identity" },
    }]);
    expect(translateMspToAcp({ method: "turn/completed", params: { terminal: "cancelled" } })).toEqual([]);
  });

  it("still decides when a refresh repeats the requirement the human was shown", () => {
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-same",
        currentRequirementId: "req-1",
        itemId: "it",
        rawArgs: {},
        toolName: "shell",
        availableChoices: [{ id: "allow" }, { id: "deny" }],
      },
    });
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/updated",
      params: {
        sessionId: "s",
        approvalId: "ap-same",
        currentRequirementId: "req-1",
        availableChoices: [{ id: "allow" }, { id: "deny" }],
      },
    });
    const effect = translatePermissionAnswer("ap-same", {
      jsonrpc: "2.0",
      id: "perm-ap-same",
      result: { outcome: { outcome: "selected", optionId: "allow" } },
    });
    expect(effect.toAcp).toEqual([]);
    expect(effect.toMsp[0]?.params?.requirementId).toBe("req-1");
    expect(effect.toMsp[0]?.params?.choiceId).toBe("allow");
    expect(effect.toMsp[0]?.params?.sessionId).toBe("s");
  });

  it("closes the tool call when the approval resolves", () => {
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-3",
        currentRequirementId: "req-1",
        itemId: "it",
        rawArgs: {},
        toolName: "t",
        availableChoices: [{ id: "allow" }],
      },
    });
    const [resolved] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/resolved",
      params: { sessionId: "s", approvalId: "ap-3" },
    });
    expect(resolved.params?.update?.sessionUpdate).toBe("tool_call_update");
    expect(resolved.params?.update && "status" in resolved.params.update ? resolved.params.update.status : "").toBe(
      "completed",
    );
  });

  it("keeps the approval after the human answers so approval/resolved can close it", () => {
    translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/request",
      params: {
        sessionId: "s",
        approvalId: "ap-held",
        currentRequirementId: "req-1",
        itemId: "it",
        rawArgs: {},
        toolName: "shell",
        availableChoices: [{ choiceId: "allow_once", decision: "approved", scope: "once" }, { choiceId: "deny", decision: "denied", scope: "once" }],
      },
    });
    const decided = translatePermissionAnswer("ap-held", {
      jsonrpc: "2.0",
      id: "perm-ap-held",
      result: { outcome: { outcome: "selected", optionId: "reject" } },
    });
    expect(decided.toMsp[0]?.method).toBe("approval/decide");
    const [resolved] = translateMspToAcp({
      jsonrpc: "2.0",
      method: "approval/resolved",
      params: { sessionId: "s", approvalId: "ap-held" },
    });
    expect(resolved.params?.update?.sessionUpdate).toBe("tool_call_update");
    expect(resolved.params?.update && "status" in resolved.params.update ? resolved.params.update.status : "").toBe(
      "failed",
    );
  });

  it("relays an MSP response to the ACP request that asked for it", () => {
    // The read loop used to hand every muse serve line to the translator,
    // which drops a response.  session/start then never reaches BotFleet.
    const [started] = translateAcpToMsp({
      jsonrpc: "2.0",
      id: 41,
      method: "session/new",
      params: { cwd: "/tmp/project", mcpServers: [] },
    });
    const [relayed] = consumeMspMessage({
      jsonrpc: "2.0",
      id: started.id,
      result: { session: { sessionId: "sess-relay" } },
    });
    expect(relayed?.id).toBe(41);
    expect(relayed?.result?.sessionId).toBe("sess-relay");
    expect(consumeMspMessage({ jsonrpc: "2.0", id: started.id, result: { session: { sessionId: "other" } } })).toEqual(
      [],
    );

    const [delta] = consumeMspMessage({
      jsonrpc: "2.0",
      method: "item/delta",
      params: { field: "text", delta: "hi" },
    });
    expect(delta?.params?.sessionId).toBe("sess-relay");
  });

  it("ignores MSP traffic it does not translate", () => {
    expect(translateMspToAcp({ jsonrpc: "2.0", method: "session/contextUsage", params: {} })).toEqual([]);
    expect(translateMspToAcp({ jsonrpc: "2.0", method: "workflow/childControl", params: {} })).toEqual([]);
  });
});

describe("permission delivery receipts", () => {
  const requireReceipt = (receipt?: string) => {
    if (!receipt) throw new Error("Missing permission receipt");
    return receipt;
  };
  const ask = (approvalId: string) => translateMspToAcp({
    method: "approval/request",
    params: {
      sessionId: "receipt-session",
      approvalId,
      currentRequirementId: "stage-1",
      availableChoices: [
        { choiceId: "opaque-once", decision: "approved", scope: "once" },
        { choiceId: "opaque-deny", decision: "denied", scope: "once" },
      ],
    },
  })[1];
  const answer = (id: string | number | null | undefined, receipt?: string, optionId = "allow") => ({
    id,
    result: {
      outcome: { outcome: "selected", optionId },
      _meta: receipt === undefined ? undefined : { botfleetPermissionReceipt: receipt },
    },
  });
  const negative = (receipt: string, requestId: string | number | null | undefined, optionId: string | null) => ({
    jsonrpc: "2.0", method: "_botfleet/permission_delivery", params: { receipt, requestId, optionId, delivered: false },
  });

  it("binds the write to one presentation and sends the old negative before a re-ask", () => {
    const approvalId = "receipt-reask";
    const initial = ask(approvalId);
    const receipt = requireReceipt(initial.params?._meta?.botfleetPermissionReceipt);
    expect(receipt).toMatch(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
    expect(JSON.stringify(initial.params?._meta)).toBe(JSON.stringify({ botfleetPermissionReceipt: receipt }));
    translateMspToAcp({
      method: "approval/updated",
      params: {
        approvalId, currentRequirementId: "stage-2",
        availableChoices: [{ choiceId: "stage-two-once", decision: "approved", scope: "once" }],
      },
    });
    const stale = translatePermissionAnswer(approvalId, answer(initial.id, receipt));
    expect(stale.toMsp).toEqual([]);
    expect(stale.toAcp[0]).toEqual(negative(receipt, initial.id, "allow"));
    const next = stale.toAcp[1];
    expect(next.method).toBe("session/request_permission");
    const nextReceipt = requireReceipt(next.params?._meta?.botfleetPermissionReceipt);
    expect(nextReceipt).not.toBe(receipt);
    expect(translatePermissionAnswer(approvalId, answer(initial.id, receipt))).toEqual({ toMsp: [], toAcp: [] });
    const forwarded = translatePermissionAnswer(approvalId, answer(next.id, nextReceipt));
    expect(forwarded.toMsp[0]?.params?.choiceId).toBe("stage-two-once");
    expect(forwarded.toAcp).toEqual([]);
    expect(forwarded.receiptAfterWrite).toEqual({ receipt: nextReceipt, requestId: next.id, optionId: "allow" });
    expect(translatePermissionAnswer(approvalId, answer(next.id, nextReceipt))).toEqual({ toMsp: [], toAcp: [] });
  });

  it.each([
    { menu: null },
    { menu: {} },
    { menu: [{ choiceId: "opaque-once", decision: "approved", scope: "once" }, false] },
  ])("cancels a malformed refresh and refuses the old receipt (%j)", ({ menu }) => {
    const approvalId = "receipt-malformed-refresh";
    const initial = ask(approvalId);
    const initialReceipt = requireReceipt(initial.params?._meta?.botfleetPermissionReceipt);
    const [cancel] = translateMspToAcp({
      method: "approval/updated",
      params: { approvalId, currentRequirementId: "stage-2", availableChoices: menu },
    });
    expect(cancel.id).not.toBe(initial.id);
    expect(cancel.params?.options).toEqual([]);
    const receipt = requireReceipt(cancel.params?._meta?.botfleetPermissionReceipt);
    expect(translatePermissionAnswer(approvalId, answer(initial.id, initialReceipt))).toEqual({
      toMsp: [], toAcp: [negative(initialReceipt, initial.id, "allow")],
    });
    expect(translateMspToAcp({
      method: "approval/updated",
      params: { approvalId, currentRequirementId: "stage-2", availableChoices: [{ id: "allow" }] },
    })).toEqual([]);
    const effect = translatePermissionAnswer(approvalId, {
      id: cancel.id, result: { outcome: { outcome: "cancelled" }, _meta: { botfleetPermissionReceipt: receipt } },
    });
    expect(effect.toMsp).toHaveLength(1);
    expect(effect.toMsp[0]).toMatchObject({ method: "turn/cancel", params: { sessionId: "receipt-session" } });
    expect(effect.toAcp).toEqual([negative(receipt, cancel.id, null)]);
    expect(effect.receiptAfterWrite).toBeUndefined();
    // A replay of the original request cannot resurrect the invalid menu.
    // Finish this presentation before the fixture reuses the same ID.
    expect(ask(approvalId)).toBeUndefined();
    const [closed] = translateMspToAcp({ method: "approval/resolved", params: { approvalId } });
    expect(closed.params?.update).toMatchObject({ status: "failed" });
  });

  it("does not apply mismatched, substituted, cancelled or stale answers as delivered selections", () => {
    const first = ask("receipt-first");
    const second = ask("receipt-second");
    const firstReceipt = requireReceipt(first.params?._meta?.botfleetPermissionReceipt);
    const secondReceipt = requireReceipt(second.params?._meta?.botfleetPermissionReceipt);
    expect(translatePermissionAnswer("receipt-first", answer(first.id, secondReceipt))).toEqual({ toMsp: [], toAcp: [] });

    const substitute = translatePermissionAnswer("receipt-first", answer(first.id, firstReceipt, "allow-session"));
    expect(substitute.toMsp[0]?.params?.choiceId).toBe("opaque-deny");
    expect(substitute.toAcp).toEqual([negative(firstReceipt, first.id, "allow-session")]);
    expect(substitute.receiptAfterWrite).toBeUndefined();

    const cancelled = translatePermissionAnswer("receipt-second", {
      id: second.id,
      result: { outcome: { outcome: "cancelled" }, _meta: { botfleetPermissionReceipt: secondReceipt } },
    });
    expect(cancelled.toMsp[0]?.params?.choiceId).toBe("opaque-deny");
    expect(cancelled.toAcp).toEqual([negative(secondReceipt, second.id, null)]);

    const gone = ask("receipt-gone");
    const goneReceipt = requireReceipt(gone.params?._meta?.botfleetPermissionReceipt);
    translateMspToAcp({ method: "approval/resolved", params: { approvalId: "receipt-gone" } });
    expect(translatePermissionAnswer("receipt-gone", answer(gone.id, goneReceipt))).toEqual({
      toMsp: [], toAcp: [negative(goneReceipt, gone.id, "allow")],
    });
  });

  it("leaves legacy approvals without an outbound receipt", () => {
    const request = ask("receipt-legacy");
    const legacy = translatePermissionAnswer("receipt-legacy", answer(request.id));
    expect(legacy.toMsp[0]?.params?.choiceId).toBe("opaque-once");
    expect(legacy.toAcp).toEqual([]);
    expect(legacy.receiptAfterWrite).toBeUndefined();
  });

  it.each([true, false])("reports the actual MSP child pipe outcome (%s)", async (writable) => {
    const fixture = `
      const { createInterface } = require("node:readline");
      const write = (value) => process.stdout.write(JSON.stringify(value) + "\\n");
      const ask = () => write({
        method: "approval/request",
        params: {
          sessionId: "fixture-session", approvalId: "fixture-approval", currentRequirementId: "fixture-stage",
          availableChoices: [{ choiceId: "server-once", decision: "approved", scope: "once" }]
        }
      });
      if (${writable}) {
        createInterface({ input: process.stdin }).on("line", (line) => {
          const message = JSON.parse(line);
          if (message.method === "approval/decide") {
            write({ method: "item/delta", params: { sessionId: "fixture-session", delta: message.params.choiceId } });
          }
        });
        ask();
      } else {
        const parent = process.ppid;
        require("node:fs").closeSync(0);
        ask();
        const quit = setInterval(() => { if (process.ppid !== parent) process.exit(0); }, 25);
        process.on("exit", () => clearInterval(quit));
      }
    `;
    const script = fileURLToPath(new URL("./muse-msp-bridge.ts", import.meta.url));
    const bridge = spawn(process.execPath, [script, "--", process.execPath, "-e", fixture], { stdio: ["pipe", "pipe", "ignore"] });
    const lines = createInterface({ input: bridge.stdout });
    interface Frame {
      id?: string;
      method?: string;
      params?: { receipt?: string; _meta?: { botfleetPermissionReceipt?: string }; update?: { content?: { text?: string } } };
    }
    const frames: Frame[] = [];
    lines.on("line", (line) => {
      // SAFETY: this fixture reads only the bridge's own stdout JSON into its minimal observation shape.
      frames.push(JSON.parse(line) as Frame);
    });
    const waitFor = (method: string) => vi.waitFor(() => {
      const frame = frames.find((value) => value.method === method);
      if (!frame) throw new Error(`The bridge did not emit ${method}`);
      return frame;
    }, { timeout: 2_000 });
    try {
      const request = await waitFor("session/request_permission");
      const receipt = requireReceipt(request.params?._meta?.botfleetPermissionReceipt);
      expect(receipt).toBeTruthy();
      bridge.stdin.write(JSON.stringify(answer(request.id, receipt)) + "\n");
      expect(await waitFor("_botfleet/permission_delivery")).toEqual({
        jsonrpc: "2.0", method: "_botfleet/permission_delivery",
        params: {
          receipt, requestId: request.id, optionId: "allow", delivered: writable,
          reason: writable ? undefined : "failed",
        },
      });
      if (writable) {
        await vi.waitFor(() => expect(frames.some((frame) => frame.params?.update?.content?.text === "server-once")).toBe(true));
      }
    } finally {
      lines.close();
      if (bridge.exitCode === null && bridge.signalCode === null) {
        const exited = once(bridge, "exit");
        bridge.kill();
        await exited;
      }
    }
  });
});

describe("child exit", () => {
  it("re-raises a signal and does not report a signal death as code 0", () => {
    expect(childExitAction(null, "SIGKILL")).toEqual({ kind: "signal", signal: "SIGKILL" });
    expect(childExitAction(null, null)).toEqual({ kind: "exit", code: 1 });
    expect(childExitAction(3, null)).toEqual({ kind: "exit", code: 3 });
    expect(childExitAction(0, null)).toEqual({ kind: "exit", code: 0 });
  });
});
