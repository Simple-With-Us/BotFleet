# The Mac Menu Bar

The native Mac menu bar carries the actions available in the window.  BF-2729 restored File and Help commands from the Electron app.  BF-2736 adds a New Bot form with a name field, Bot Settings, hover help, and readable activity in imported transcripts.

## What Each Menu Has

- **BotFleet:**  About BotFleet, Settings (⌘,), Services, Hide, Quit.
- **File** includes New Bot… (⌘N), New Thread… (⌘T), New Room… (⇧⌘N), Export Bots…, Export All Conversations…, Import Bots…, Open Data Folder, and Close Window (⌘W).  New Bot… opens a form for naming the bot.  Open Data Folder shows the Mac app’s data directory in Finder.
- **Bot** has Bot Settings… and Delete Bot… for the selected bot.  The same actions are in the bot’s sidebar context menu and the visible Bot Actions menu above Conversations in the middle column.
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

# Named bot creation, profile changes, legacy transcript readback, and scrollback.
swift test --package-path ios --filter 'ProfileClientTests|NativeDesktopChatTests|NativeDesktopFleetSourceTests|storeImporterPreservesMessageMetadata|ActivityRunsTests'

# The paired phone cannot reach the computer-only import and export routes.
pnpm vitest run companion/test/ios-client-parity.test.ts server/team-preview.test.ts server/team-preview-route.test.ts

# The window builds with the menus.
cd ios && xcodegen generate
xcodebuild -project BotFleet.xcodeproj -scheme BotFleetMac -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

Native Mac UI is verified through code review and CI, per the repository rule.  New Thread… and New Room… work on a harness and on This Mac’s native engine.  The action is unavailable while the bot is working, a room is selected, or creation is already in progress.  A harness may also refuse it when the workspace keeps one conversation per bot.  The sidebar reports a refusal.

## On An Installed App

Use a disposable data store with fixture bots for these checks.

1. Open File › New Bot… (⌘N).  Confirm it opens a form with a focused **Name** field, **Create Bot**, and **Cancel**.  Check that a blank or whitespace-only name keeps **Create Bot** disabled.  Type a name and choose **Cancel**, then confirm the roster is unchanged.  Open the form again, enter a name, and choose **Create Bot**.  Confirm the new bot is selected and its conversation is visible.  The sidebar footer contains **Settings**.
2. File › Open Data Folder opens the data folder itself in Finder, hidden folder or not.
3. File › Close Window (⌘W) still closes the window.
4. Help › BotFleet Documentation opens the repository in the default browser.
5. Select a bot that is idle and press ⌘T.  A new conversation opens on it and the window shows it, under Main Thread in the middle column.
6. Repeat on This Mac with the Node harness uninstalled.  Send a message into the new conversation, return to Main Thread, and confirm the transcripts are separate.  Reopen the app and confirm the new conversation and its transcript are still available.  New Thread… is unavailable with a room selected, while the selected bot is working, or during creation.
7. File › Export Bots… opens a save panel named after the team.  Save it and the sidebar says how many bots were exported;  cancel it and nothing is saved or said.  Open the file:  it is the playbook, as Markdown.
8. File › Export All Conversations… opens a save panel named `botfleet-conversations-<today or yesterday>.json`, by the harness's own clock.  Save it, open it, and check that it is indented JSON with every conversation and that its count matches the sidebar's notice.
9. Confirm both export commands are disabled while disconnected or while an export is in progress.  With the harness absent in the fixture environment and the native store connected, create a secondary conversation and save both files again.  Export Bots… saves a Markdown playbook, in the harness's own shape and byte for byte (BF-2730).  Export All Conversations… includes the main and secondary conversations, with each conversation's own messages.
10. On This Mac with two fixture bots, press ⇧⌘N, select both bots and Everyone Responds, and create a room.  Confirm it opens and appears under Rooms.  Send one fixture prompt and check for one user message followed by both replies, attributed in room order.  Use Stop Active Turn during a slow fixture reply and confirm the room becomes idle.
11. Reopen the app in the same fixture and select the room.  Confirm its messages and attributions remain.  Export All Conversations… includes the room transcript and Export Bots… includes its setup.
12. In the sheet, choose a lead bot and remove it from the selection.  The lead moves to the first selected member.
13. Open **Bot Settings…** by right-clicking a bot in the sidebar, using **Bot Actions** in the middle column, and choosing **Bot › Bot Settings…** in the menu bar.  Confirm each opens settings for the intended bot with **Name**, **Title**, **Description**, and **Notifications** prefilled.
14. Change all four settings and choose **Save Settings**.  Check the new name in the sidebar and reopen settings to confirm all four changes survive.  Make another edit and choose **Cancel**, then reopen settings and confirm the last saved values are still present.
15. Choose **Delete Bot…** for a disposable bot.  Confirm the dialog identifies the bot and explains that deletion permanently removes the bot and its conversations and stops its scheduled work.  Choose **Cancel** and confirm the bot remains.  Reopen the confirmation, choose **Delete Bot**, and verify the bot is gone from the roster.

16. Against a throwaway harness, save a BotFleet playbook, choose it in **Import Bots…**, and check that the preview does not add anything.  Import it, then undo and confirm that the new bots are archived, new rooms and routines are removed, and any replaced bots and chiefs are restored.
17. Scout a folder whose path contains a space and `+`.  Confirm that the listed bots are not created until Import and that the room opens on the exact folder.  On a server, enter a path on that server instead of picking a local folder.
18. Disconnect or switch hosts with a preview open.  The sheet must not send an import or undo to the newly shown host.  On This Mac with only the native engine, the menu item is off.

## Hover Help

Pause the pointer on **Settings** in the sidebar and **Bot Actions** in the middle column.  Check that the hints describe the actions and name the selected bot where appropriate.  In a fixture conversation, hover over the composer’s microphone when idle and while recording, and the send and stop icons in their respective states.  Check that the help follows the action currently available.  In **Settings › Phone**, hover over **Show Pairing Code** and **Close Code** and verify the help describes creating or invalidating the code.

## Imported Transcripts

Use a disposable native store with a conversation imported from fixture legacy `bots.json` and `messages.db`.  Include an ordinary message containing literal JSON, a completed tool step with a target and detail, and consecutive completed steps from the same bot with one success and one failure.

1. Open the imported conversation and check that the ordinary JSON still appears as the original message text.
2. Find the single tool step and confirm it shows the tool name and **Done**.  Click its title and check its duration, target, and detail against the fixture.
3. Find the consecutive steps and confirm they appear as one collapsed activity row with a failure count.  Expand it and verify the individual **Done** and **Failed** steps are in order.  Hover over the activity disclosure before and after expanding to check that its help changes with the state.
4. Read a settled bot reply and a short prompt.  The reply shows the bot’s name.  The prompt sits by itself in a compact, tinted bubble on the right.

## Earlier Messages

Seed a disposable conversation with more than 100 messages, including messages with identical timestamps.  On the native engine and on an isolated harness, open the conversation and check that it starts at the latest message.

1. Scroll to the top and choose **Load Earlier Messages**.  The former first message stays in view.  Scroll upward to see the added rows and verify their order.
2. Continue loading until the earliest message is visible.  The loading button disappears at the beginning of the conversation.
3. Scroll up again and append a reply to the fixture.  Verify the visible conversation holds its place and **Jump to Latest** takes you to the reply.
4. Repeat with the window near the latest message.  The next reply remains visible as it arrives.
5. Delay the earlier page, choose **Jump to Latest** while it loads, and then let the page finish.  The window stays at the latest message and the earlier page becomes available above.

## Questions And Captured Screenshots

Use an isolated harness with a waiting question, a permission request, an inline PNG, and a historical screenshot with only `hasImage` in its message row.  Each screenshot should have a caption.

1. Answer the question using a choice, then repeat with a typed answer.  The harness receives one answer for the displayed request.  The thread shows the settled answer when the harness updates the card.
2. Check that the permission card shows any hold explanation.  Select **Deny** in the fixture and check that the harness receives a denial for that request.  An engine choice labeled “Always allow” appears as “Allow once.”
3. Click each screenshot row.  Both captions stay visible, and the historical image is requested only when opened.  **Copy Image** copies the original PNG or JPEG bytes.
4. Switch to a separate fixture showing a native transcript.  Inline screenshots still open.  A screenshot whose pixels live only on the harness reports that it is unavailable, and historical requests display their details as part of the transcript.

## What Is Still Open

- **Open Logs Folder** is not carried over, as above.
- **View's Automations & Routines, Resource Triggers, Computer Control and Skills & Plugins** were main views in the Electron app and are Settings sections or nothing in the native window;  whether they come back as window sections is the owner's call.
- **The playbook and the conversations file work on the app's own engine** (This Mac with the harness uninstalled) since BF-2730, and the native playbook is byte for byte the harness's own file.  Rooms work there too since BF-2732.
