# Native Servers Settings

BF-2603 implements slice 6 of the approved native server plan.  Settings › Servers lists the editable This Mac anchor and saved servers.  Add saves metadata; Test verifies an exact origin and enrolls a fresh token after the complete handshake succeeds.  Rename changes only a display name.  Remove checks the current connection, controller, leases, and saved/applied selections before deleting a token and metadata.

The app starts on This Mac, or on the server that an applied `serverFirst` placement names (BF-2721).  Adding or testing a server does not change chat, actions, events, placement, or the current connection; only Show In The Window does.  A saved remote origin cannot be edited in place.  This Mac has an explicit loopback HTTP address edit; the general store operation continues to reject origin changes.

## Isolated Recipe

Run on a Mac with the repository's Swift toolchain:

```sh
swift test --package-path ios --filter 'ServersCoordinatorTests|SavedHostsTests|ServerHandshakeTests|MacPhase3VoiceSystemUITests|MacLocalConnectionBootstrapTests|MacWindowRouteTests|JobsTests'
```

The fixtures use private temporary host stores, fake credentials and a stub URL protocol.  They never open the real Keychain, start a server, contact the running harness, or change its data.  The coordinator fixtures check pinning, credential failure compensation, partial removal failure, current-connection/controller/lease/selection refusals, and stale handshake completion after rename, removal, cancellation and local edits.  A suspended metadata commit proves that Cancel cannot invalidate an enrollment in its committing phase.  An unrelated suspended settings mutation produces an explicit retest message.

The bootstrap fixtures suspend the initial saved-host load, then disconnect or cancel startup before releasing it.  Neither case connects.  A successful load chooses only the saved This Mac record, even when a remote record appears first, while a failed or anchorless load stays disconnected.

The request fixtures check all read-only handshake routes, exact identity pins, authentication, missing routes, placement wire mismatch, optional capacity values, and rejection of malformed capacity.  Displayed capacity uses reported cores, GB RAM and GB free on the data volume; absent values remain unknown.  Sample timestamps are milliseconds on the wire and use the owner's clock when displayed.

Placement wire version `1` is independent of the health/resources product version.  Swift enrollment and `shared/placement.test.ts` read the same fixture, `ios/Tests/CompanionCoreTests/Fixtures/placement-wire-version.json`, and check their compile-time wire constants against it.  Missing placement routes produce an update-server explanation and never enable a placement mode.

## Persistence And Recovery

`hosts.json` lives in `MacPersistencePolicyStore.dataDir`, with the existing private-file checks and atomic writes.  Tokens live only in the per-user saved-host Keychain namespace, bound to the record UUID, exact origin and optional server identity pin.  Enrollment inserts a token atomically without replacing an existing credential.  An old unpinned credential requires removing the record and adding it again with a fresh token.

If saving a new pin fails, the coordinator deletes only the newly inserted credential.  If that compensation fails, the status explicitly requires removal before reenrollment.  Remove deletes the token first; a token-delete failure leaves the metadata in place.  If metadata deletion then fails, the app says the token was deleted and the saved server remains, so Remove can be retried.  Existing Control host files are not imported.

The native Mac UI is verified by code review and an unsigned `BotFleetMac` build after generating the project from `ios/project.yml`.  No running app or owner screenshot is required.

## Recorded Gate Boundary

The required Linux gate completed before the foundation merge and startup cancellation fix.  Typecheck passed; the full test run exited 1 with 37 failed, 12196 passed and 26 skipped tests across 720 files, taking 2210.37 seconds.  Its complete log is retained as `codex-bf2603-required-gate.log` in the task's external scratch evidence.  Comparing failure headers with `codex-bf2599-test.log` retained all 36 preceding headers and removed none.  The sole added header is `server/index.test.ts > harness HTTP API > holds deferred fallback ownership across targeted and unrelated provider reloads`; its assertion says `instance cleanup writes did not settle within 6000ms`.  This comparison does not establish a cause.

The complete Mac Swift run before the startup fix passed 1029 XCTest cases.  Swift Testing ran 256 cases with one issue: the unchanged `MacCuaDriverTests.swift:174` assertion that active displays must be nonempty returned an empty display list in the validation context.  The full gate is therefore not reported as passing.  After merging the foundation and adding the startup fence, the focused Swift command above passed 91 tests; typecheck, lint baseline and all four placement contract tests also passed.  Unsigned Mac and iOS simulator builds passed against those same Swift sources.  The later peer packaged-owner startup merge changed only its two updater JavaScript files, preserving the Swift source hashes and the telemetry inventory row.  Its scoped updater test file passed all 119 tests after the merge.

## Showing A Server In The Window (BF-2721)

Settings › Servers gives every host a Show In The Window button.  A server connects through the owner gate in front of it, with the credential that Test enrolled for that exact origin, and reaches the same harness API the window uses on This Mac: listing bots, reading a thread, sending a turn, stopping a turn and adding a bot work on the server.  A server that was never tested has no saved credential, so its button stays off and its help says to test it first.

Nothing of the server runs on this Mac.  While a server is shown, a message goes to that server or nowhere; it is never handed to the native engine, and a lost connection is shown as a retry, never replaced by This Mac.  The status pill names the server, as in `Connected (Fleet Server)`.  The window shows one host at a time and empties itself when the host changes, so bots of one host never appear under another's name.  The Fleet menu's Show This Mac In The Window is the way back, and Reconnect (⌘R) reconnects to whichever host is shown.  The Fleet menu's Show A Server In The Window lists the tested servers by name and moves the window to one of them, so a server can be shown without opening Settings.  When two listed servers share a name, each entry also names its address, so two entries that read the same never lead to different hosts.

The lifecycle settings, the startup policy and the server controls always address the harness on This Mac, whichever host the window shows, so they are never sent to a server and the Settings toggles for them keep working.  Shut Down Server & Local VM is off on a server's window, because it acts on this Mac while the window shows another computer.  The event stream is asked for no screen frames while a server is shown.  A server connection ends, instead of retrying, when the gate refuses the saved credential (401 or 403) or the saved record cannot be dialed; a network failure retries with the same backoff as This Mac.

At launch the window opens on the server the applied `serverFirst` placement names, when that server has been tested, and on This Mac otherwise.  The saved selection alone is not followed: `applied` is what the controller confirmed.

### Isolated Recipe

The route, the launch choice and the per-connection plan are pure types in CompanionCore and run in the command above (`MacWindowRouteTests`).  They cover: the servers the Fleet menu lists (the tested ones, in name order, and what a shared name is called), the route for This Mac and for a server, which records a route shows, the pill label, following an applied `serverFirst` placement, ignoring a selection that was saved but never applied, every other placement, never opening on an untested server, This Mac keeping everything it did, a server asked for no screen frames, and a server stopping on a refused credential while still retrying a network failure.  The bootstrap fixtures also cover a preferred server that dials, one that cannot dial and falls back to This Mac, and no preference at all.

### On An Installed App

1. In Settings › Servers, add the server and choose Test with its token until the row says it was reached.
2. Choose Show In The Window on that row.  The pill reads `Connected (<server name>)` and the sidebar lists the server's bots.
3. Send one message to a server bot from the window and read the reply there.
4. Choose Fleet › Show This Mac In The Window.  The pill names this Mac again and the sidebar lists only this Mac's bots.
