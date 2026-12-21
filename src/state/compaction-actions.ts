/** Ordering gate for the settings panel's Compact Now / Revert pair.
 *
 * Compact Now is not one click but two: it first waits for the queued
 * settings save to be confirmed, and only then posts.  Revert posts
 * its clear at once.  Without a gate, a Revert clicked while a
 * Compact Now is still waiting on its confirmation lands first — and
 * the compact then posts after the clear and recreates the coverage
 * the revert just removed.  The gate makes the pair serial in effect:
 * beginning a compact supersedes any earlier pending one, and a
 * revert cancels whichever compact is still pending, so the last
 * action the person took is the one whose write lands. */
export class CompactionActionGate {
  private sequence = 0;

  /** Begin a Compact Now and return the token its POST must still
   * hold when the settings confirmation resolves. */
  beginCompact(): number {
    return ++this.sequence;
  }

  /** Revert: cancel any compact still waiting on its confirmation.
   * Its POST must never land after the clear it raced. */
  cancelCompact(): void {
    this.sequence++;
  }

  /** Whether the compact that began with `token` may still post. */
  compactMayPost(token: number): boolean {
    return token === this.sequence;
  }
}
