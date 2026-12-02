# The Mac Menu Bar

BF-2729.  The native Mac app's menu bar carries what the window can do.  The Electron app's File and Help menus had items the first native release left out;  the first slice brought back the ones that start something, and the second brings back the two exports and the new room.  What is still open is listed at the end.

## What Each Menu Has

- **BotFleet:**  About BotFleet, Settings (⌘,), Services, Hide, Quit.
- **File:**  New Bot… (⌘N), the action the sidebar's add button runs;  New Thread… (⌘T), a new conversation on the selected bot, which the window then shows;  New Room… (⇧⌘N), the phone's room sheet, which the window then shows;  Export Bots… and Export All Conversations…, the two files below; Import Bots…, the team library panel; Open Data Folder, the folder this app keeps its data in on this Mac (its home folder's `.botfleet` unless the app was given another), opened in Finder;  Close Window (⌘W), the menu's own.
- **Edit, View, Window:**  the system's, with the sidebar and full-screen rows.
- **Fleet:**  Reconnect;  Show This Mac In The Window, only while a server is in the window;  Show A Server In The Window, only while a tested server is saved;  Stop Active Turn, Stop Desktop Control (Emergency Stop), Shut Down Server & Local VM, Start Shared VM, Stop Local VMs, Start Server, and the Settings sections.
- **BotFleet › Check For Updates.**
- **Help:**  BotFleet Documentation, the repository's README and `docs` folder in the default browser, beside the system's search field.  That is where the Electron app's Help item went;  the product's site is a landing page with no documentation on it today.

The native app keeps no log folder:  it writes to the system log, which Console shows under the app's name.  Open Logs Folder is therefore not carried over as it was.

## The Two Exports

Both read the host the window shows, This Mac's harness or a server, and save a file where the save panel says.  The panel is a sheet on the window while the window is on screen, and stands alone while the window is closed or in the Dock, since the File menu works then too.  Cancelling the panel saves nothing and says nothing;  a saved file is announced where the sidebar shows fleet actions, and a refusal is shown there in red.

- **Export Bots…** asks `POST /api/teams/export` for the package and saves it as `<team name>.md`, the name in lower-case words joined by hyphens, or `botfleet-team.md` when the team has no name.  It is the file the desktop app saved from the same route.  On a Mac that runs the app's own engine the file is built from this Mac's store instead, in the harness's own shape and byte for byte, so a reader of the file cannot tell which route wrote it (BF-2730).
- **Export All Conversations…** asks `GET /api/transcripts/export` and saves the answer as `botfleet-conversations-<date>.json`, dated by the harness's own stamp.  Line breaks and two spaces of indentation are added for reading;  a string's bytes, a number and the key order are the harness's own.  It is export only, as before:  a transcript is tied to the machine that made it.

The paired phone is refused both routes by the sidecar on purpose, because a playbook is imported and exported on the computer.  So both are built in `MacFileExports.swift`, which compiles on the Mac only, and reach the harness through `CompanionClient.computerRoute`, a transport that takes its path as an argument.  `Client.swift` stays the list of routes the phone can reach, and the parity test holds the line three ways:  the file is wrapped whole in `#if os(macOS)`, each of its routes is one the sidecar refuses, and no file the phone compiles calls the transport.

Export All Conversations… reads whichever host the window shows.  A harness answers it;  the app's own engine, which answers This Mac when the harness is uninstalled (BF-2705), is read from the app's own store and written in the same file shape (BF-2730), so a reader of the file does not have to know which route wrote it.  Export Bots… asks the harness for the playbook; on the app's own engine the file is built from this Mac's store, and the native file is checked against the harness's own file byte for byte.  Both rows are off while the window is not connected, and while one export is already running.

## Import Bots

File › Import Bots… opens the team library for the connected harness shown in the window.  The row is on only while that host is a harness or a server, because the preview route is a harness route.  Choose a playbook from File › Export Bots… or a JSON team file, and review its bots, rooms and paused routines before importing.  Import adds new bots by default; **Archive Existing Bots** archives the visible roster without deleting its conversations.

For a project, choose a local folder or enter a path **on the shown server**.  Scout shows the proposed bots and a room name; use **Find Community Bots** to review and pick optional additions.  None of those actions makes anything until **Import**.

After import, **Undo Import** stays in the sheet.  It removes only the new rooms and routines named on the import receipt, archives the new bots, then restores any bots and chiefs archived by the import.  If an undo step is refused, retrying starts there rather than replaying completed steps.

The sheet never changes its destination.  Switching hosts or replacing the original connection requires a new preview; a pending undo can resume against the same original host while the sheet is open.  A newer Chief Of Staff selection is never replaced by undo.  A harness without the preview route cannot import a file through this panel; the app does not fall back to an unpreviewed write.  The harness-free native engine and paired phone do not expose these team routes.  Browsing the general catalog and fetching a playbook by GitHub URL remain desktop-only.

## New Room

File › New Room… (⇧⌘N) opens the room sheet on the Mac with a name, working directory, bulletin, default responder, and member bots.  On This Mac, the native engine saves the room and its conversation together.  A connected server creates the room through the harness.  The window selects the new room and lists it under Rooms.  The sheet shows any refusal and stays open.

Members keep the roster order.  An explicit bot mention takes precedence over the default responder.  Everyone Responds runs eligible members in room order, and each reply shows its bot.  A room keeps its own transcript through reopen, separate from each member’s conversations.  Stop Active Turn cancels the current round.  The composer accepts another message once the active provider has finished stopping.

## Isolated Recipe

Run on a Mac with the repository's Swift toolchain:

```sh
# Where the Help item leads, which conversation New Thread opened, the export
# file names and indentation, the room form's rules, room persistence, routing, and cancellation.
swift test --package-path ios --filter 'MacMenuDestinationsTests|MacThreadListTests|MacFileExportsTests|MacNativeConversationExportTests|MacNativePlaybookExportTests|MacTeamImportTests|NativeRoomPersistenceTests|NativeDesktopRoomServiceTests|NativeDesktopChatTests'

# The paired phone cannot reach the computer-only import and export routes.
pnpm vitest run companion/test/ios-client-parity.test.ts server/team-preview.test.ts server/team-preview-route.test.ts

# The window builds with the menus.
cd ios && xcodegen generate
xcodebuild -project BotFleet.xcodeproj -scheme BotFleetMac -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

Native Mac UI is verified through code review and CI, per the repository rule.  New Thread… and New Room… work on a harness and on This Mac’s native engine.  The action is unavailable while the bot is working, a room is selected, or creation is already in progress.  A harness may also refuse it when the workspace keeps one conversation per bot.  The sidebar reports a refusal.

## On An Installed App

1. File › New Bot… (⌘N) adds a bot exactly as the sidebar's plus does, and is off when the sidebar's plus is off.
2. File › Open Data Folder opens the data folder itself in Finder, hidden folder or not.
3. File › Close Window (⌘W) still closes the window.
4. Help › BotFleet Documentation opens the repository in the default browser.
5. Select a bot that is idle and press ⌘T.  A new conversation opens on it and the window shows it, under Main Thread in the middle column.
6. Repeat on This Mac with the Node harness uninstalled.  Send a message into the new conversation, return to Main Thread, and confirm the transcripts are separate.  Reopen the app and confirm the new conversation and its transcript are still available.  New Thread… is unavailable with a room selected, while the selected bot is working, or during creation.
7. File › Export Bots… opens a save panel named after the team.  Save it and the sidebar says how many bots were exported;  cancel it and nothing is saved or said.  Open the file:  it is the playbook, as Markdown.
8. File › Export All Conversations… opens a save panel named `botfleet-conversations-<today or yesterday>.json`, by the harness's own clock.  Save it, open it, and check that it is indented JSON with every conversation and that its count matches the sidebar's notice.
9. With the window disconnected or while an export is running, both export rows are off.  On This Mac, both exports use the native store.
10. On This Mac with two fixture bots, press ⇧⌘N, select both bots and Everyone Responds, and create a room.  Confirm it opens and appears under Rooms.  Send one fixture prompt and check for one user message followed by both replies, attributed in room order.  Use Stop Active Turn during a slow fixture reply and confirm the room becomes idle.
11. Reopen the app in the same fixture and select the room.  Confirm its messages and attributions remain.  Export All Conversations… includes the room transcript and Export Bots… includes its setup.
12. In the sheet, choose a lead bot and remove it from the selection.  The lead moves to the first selected member.
13. Against a throwaway harness, save a BotFleet playbook, choose it in **Import Bots…**, and check that the preview does not add anything.  Import it, then undo and confirm that the new bots are archived, new rooms and routines are removed, and any replaced bots and chiefs are restored.
14. Scout a folder whose path contains a space and `+`.  Confirm that the listed bots are not created until Import and that the room opens on the exact folder.  On a server, enter a path on that server instead of picking a local folder.
15. Disconnect or switch hosts with a preview open.  The sheet must not send an import or undo to the newly shown host.  On This Mac with only the native engine, the menu item is off.

## What Is Still Open

- **Open Logs Folder** is not carried over, as above.
- **View's Automations & Routines, Resource Triggers, Computer Control and Skills & Plugins** were main views in the Electron app and are Settings sections or nothing in the native window;  whether they come back as window sections is the owner's call.
- **The playbook and the conversations file work on the app's own engine** (This Mac with the harness uninstalled) since BF-2730, and the native playbook is byte for byte the harness's own file.  Rooms work there too since BF-2732.
