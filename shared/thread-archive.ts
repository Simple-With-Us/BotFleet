// Per-thread archive — one conversation put away, not the whole bot.
//
// BotFleet already archives a WHOLE bot (its `hidden` flag): the bot leaves
// the active roster and stays there until a person brings it back.  This is
// the narrower thing — one thread of one bot is put away while its siblings
// keep working, and the thread itself keeps everything it had.
//
// Archiving hides a conversation from the active list.  It never stops it.
// The transcript, the provider session and the automation keys all stay
// exactly where they were, so a routine or a webhook that fires into an
// archived thread still appends to it, and the thread stays archived until
// a person unarchives it.
//
// The rest of the contract is that archiving is reversible, and that
// NOTHING unarchives a thread on its own: no clock runs out, no sweep
// clears it, and no incoming message brings it back.  Only a person does,
// by asking for the conversation back.
//
// Everything here is pure and shared, so the harness (`server/store.ts`,
// `server/index.ts`) and every later surface — the sidebar, the paired
// phone, the native window — answer "is this archived?" the same way, from
// the same field.

/** Archived right now.
 *
 * Absent means not archived, so a record written before archiving existed
 * reads as live without a migration.  A timestamp is when the thread was put
 * away, and it never expires on a clock. */
export function isThreadArchived(archivedAt: number | undefined): boolean {
  return archivedAt !== undefined;
}

/** The stamp a record should carry after an archive or an unarchive.
 *
 * Archiving stamps the moment the thread was put away.  Unarchiving leaves
 * nothing behind: the field is absent again rather than zero or a sentinel,
 * which is how "not archived" travels everywhere else.
 *
 * A thread that already carries a stamp is already archived, so asking again
 * keeps the stamp it has: the record still says when the thread was put
 * away, and asking twice does not make that later.
 *
 * Pure — the caller applies the answer to its own record. */
export function applyArchive(
  record: { archivedAt?: number },
  archived: boolean,
  now = Date.now(),
): number | undefined {
  if (!archived) return undefined;
  return record.archivedAt ?? now;
}
