import { z } from "zod";
import type { GroupDefaultResponder, GroupRecord } from "./store.ts";

const id = z.string().max(128).regex(/^[\w-]+$/);
const roomIdentity = { threadId: id, createdAt: z.number().int().nonnegative() };
const responder = z.discriminatedUnion("kind", [
  z.strictObject({ kind: z.literal("member"), botId: id }),
  z.strictObject({ kind: z.literal("everyone") }),
  z.strictObject({ kind: z.literal("mentions") }),
]);
// Match the existing Room PATCH and Swift String.utf16 counts, including
// two code units per supplementary character.
const roomName = (limit: number) => z.string().refine((value) => value.length <= limit && !value.includes("\0"));
// Allow longer names from legacy project imports to be replaced while
// keeping the current limit for new names.
const MAX_EXPECTED_ROOM_NAME_LENGTH = 16_384;

export const scopedRoomEditSchema = z.strictObject({
  roomEdit: z.union([
    z.strictObject({
      ...roomIdentity,
      expectedName: roomName(MAX_EXPECTED_ROOM_NAME_LENGTH),
      name: roomName(100).refine((value) => value.length > 0 && value === value.trim()),
    }),
    z.strictObject({
      ...roomIdentity,
      expectedMemberIds: z.array(id),
      expectedDefaultResponder: responder,
      defaultResponder: responder,
    }),
  ]),
});

export type RoomEdit = z.infer<typeof scopedRoomEditSchema>["roomEdit"];
type CurrentRoom = Pick<GroupRecord, "threadId" | "createdAt" | "name" | "memberIds" | "defaultResponder">;
type RoomEditResult =
  | { ok: true; patch: { name: string } | { defaultResponder: GroupDefaultResponder } }
  | { ok: false; status: 400 | 409; error: string };

/** Use the same ordered member IDs sent to the client for the comparison. */
export function compareScopedRoomEdit(
  edit: RoomEdit,
  room: CurrentRoom,
  isUsableMember: (id: string) => boolean,
): RoomEditResult {
  if (room.threadId !== edit.threadId || room.createdAt !== edit.createdAt) {
    return { ok: false, status: 409, error: "this room or conversation changed" };
  }
  if ("name" in edit) {
    if (room.name !== edit.expectedName) return { ok: false, status: 409, error: "this room's name changed" };
    return { ok: true, patch: { name: edit.name } };
  }
  const expected = edit.expectedDefaultResponder;
  const current = room.defaultResponder;
  if (
    current.kind !== expected.kind ||
    (current.kind === "member" && expected.kind === "member" && current.botId !== expected.botId) ||
    room.memberIds.length !== edit.expectedMemberIds.length ||
    room.memberIds.some((id, index) => id !== edit.expectedMemberIds[index])
  ) {
    return { ok: false, status: 409, error: "this room's members or default responder changed" };
  }
  const next = edit.defaultResponder;
  if (next.kind === "member" && (!room.memberIds.includes(next.botId) || !isUsableMember(next.botId))) {
    return { ok: false, status: 400, error: "the default responder must be an available room member" };
  }
  return { ok: true, patch: { defaultResponder: next } };
}
