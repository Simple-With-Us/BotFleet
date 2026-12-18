import { describe, expect, it } from "vitest";
import { compareScopedRoomEdit, scopedRoomEditSchema } from "./scoped-room-edit.ts";

const identity = { threadId: "thread-a", createdAt: 123 };
const rename = { ...identity, expectedName: "Before", name: "After" };
const members = {
  expectedMemberIds: ["bot-a", "bot-b"],
  expectedDefaultResponder: { kind: "member", botId: "bot-a" },
  defaultResponder: { kind: "member", botId: "bot-b" },
} as const;
const reroute = { ...identity, ...members };
const current = {
  ...identity,
  name: "Before",
  memberIds: [...members.expectedMemberIds],
  defaultResponder: members.expectedDefaultResponder,
};

describe("scoped room edit", () => {
  it.each([
    { roomEdit: rename, name: "Other name" },
    { roomEdit: { ...rename, ...members } },
    { roomEdit: { ...rename, threadId: "" } },
    { roomEdit: { ...rename, threadId: "t".repeat(129) } },
    { roomEdit: { ...reroute, expectedMemberIds: ["b".repeat(129)] } },
    { roomEdit: { ...reroute, defaultResponder: { kind: "member", botId: "b".repeat(129) } } },
    { roomEdit: { ...rename, name: "\ufeffAfter" } },
    { roomEdit: { ...rename, name: "After\ufeff" } },
    { roomEdit: { ...rename, createdAt: "123" } },
    { roomEdit: { ...rename, expectedName: "x".repeat(16_385) } },
    { roomEdit: { ...rename, name: "   " } },
    { roomEdit: { ...rename, name: "\ufeffAfter" } },
    { roomEdit: { ...rename, name: "After " } },
    { roomEdit: { ...rename, name: "x".repeat(101) } },
    { roomEdit: { ...rename, name: "Before\0After" } },
    { roomEdit: { ...reroute, expectedMemberIds: ["bot-a", 2] } },
    { roomEdit: { ...reroute, defaultResponder: { kind: "member" } } },
    { roomEdit: { ...reroute, expectedDefaultResponder: { kind: "everyone", botId: "bot-a" } } },
  ])("rejects malformed or mixed edits", (payload) => {
    expect(scopedRoomEditSchema.safeParse(payload).success).toBe(false);
  });

  it("measures both names in the same UTF-16 units as the existing Room editor", () => {
    const expectedName = "😀".repeat(8_192);
    const name = "😀".repeat(50);
    const roomEdit = { ...rename, expectedName, name };
    expect(scopedRoomEditSchema.safeParse({ roomEdit }).success).toBe(true);
    expect(scopedRoomEditSchema.safeParse({ roomEdit: { ...roomEdit, name: name + "a" } }).success).toBe(false);
    expect(scopedRoomEditSchema.safeParse({ roomEdit: { ...roomEdit, expectedName: expectedName + "a" } }).success).toBe(false);
  });

  it("accepts a route identifier at the length limit", () => {
    expect(scopedRoomEditSchema.safeParse({ roomEdit: { ...rename, threadId: "t".repeat(128) } }).success).toBe(true);
  });

  it("compares the original name exactly and preserves the submitted spelling", () => {
    const { roomEdit } = scopedRoomEditSchema.parse({ roomEdit: rename });
    const room = { ...current, memberIds: [], defaultResponder: { kind: "mentions" } as const };
    expect(compareScopedRoomEdit(roomEdit, room, () => false)).toEqual({ ok: true, patch: { name: "After" } });
    expect(compareScopedRoomEdit({ ...roomEdit, expectedName: " Before " }, room, () => false))
      .toMatchObject({ ok: false, status: 409 });
  });

  it("can replace a legacy name at the expected-name limit without trimming it", () => {
    const expectedName = ` ${"x".repeat(16_382)} `;
    const { roomEdit } = scopedRoomEditSchema.parse({ roomEdit: { ...rename, expectedName } });
    expect(compareScopedRoomEdit(roomEdit, { ...current, name: expectedName }, () => false))
      .toEqual({ ok: true, patch: { name: "After" } });
    expect(compareScopedRoomEdit(roomEdit, { ...current, name: expectedName.trim() }, () => false))
      .toMatchObject({ ok: false, status: 409 });
  });

  it("matches the active thread, creation date, ordered members and exact responder", () => {
    const { roomEdit } = scopedRoomEditSchema.parse({ roomEdit: reroute });
    for (const room of [
      { ...current, threadId: "thread-b" },
      { ...current, createdAt: 456 },
      { ...current, memberIds: ["bot-b", "bot-a"] },
      { ...current, memberIds: ["bot-a"] },
      { ...current, defaultResponder: { kind: "member", botId: "bot-b" } as const },
    ]) {
      expect(compareScopedRoomEdit(roomEdit, room, () => true)).toMatchObject({ ok: false, status: 409 });
    }
    expect(compareScopedRoomEdit(roomEdit, { ...current, name: "Another name" }, () => true))
      .toEqual({ ok: true, patch: { defaultResponder: reroute.defaultResponder } });
    expect(compareScopedRoomEdit(roomEdit, current, () => false)).toMatchObject({ ok: false, status: 400 });
  });
});
