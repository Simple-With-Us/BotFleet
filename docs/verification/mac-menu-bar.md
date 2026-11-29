# The Mac Menu Bar

BF-2729.  The native Mac app's menu bar carries what the window can do.  The Electron app's File and Help menus had items the first native release left out;  the first slice brought back the ones that start something, and the second brings back the two exports and the new room.  What is still open is listed at the end.

## What Each Menu Has

- **BotFleet:**  About BotFleet, Settings (⌘,), Services, Hide, Quit.
- **File:**  New Bot… (⌘N), the action the sidebar's add button runs;  New Thread… (⌘T), a new conversation on the selected bot, which the window then shows;  New Room… (⇧⌘N), the phone's room sheet, which the window then shows;  Export Bots… and Export All Conversations…, the two files below;  Open Data Folder, the folder this app keeps its data in on this Mac (its home folder's `.botfleet` unless the app was given another), opened in Finder;  Close Window (⌘W), the menu's own.
- **Edit, View, Window:**  the system's, with the sidebar and full-screen rows.
- **Fleet:**  Reconnect;  Show This Mac In The Window, only while a server is in the window;  Show A Server In The Window, only while a tested server is saved;  Stop Active Turn, Stop Desktop Control (Emergency Stop), Shut Down Server & Local VM, Start Shared VM, Stop Local VMs, Start Server, and the Settings sections.
- **BotFleet › Check For Updates.**
- **Help:**  BotFleet Documentation, the repository's README and `docs` folder in the default browser, beside the system's search field.  That is where the Electron app's Help item went;  the product's site is a landing page with no documentation on it today.

The native app keeps no log folder:  it writes to the system log, which Console shows under the app's name.  Open Logs Folder is therefore not carried over as it was.

## Isolated Recipe

Run on a Mac with the repository's Swift toolchain:

```sh
# Where the Help item leads, and which conversation New Thread opened.
swift test --package-path ios --filter 'MacMenuDestinationsTests|MacThreadListTests'

# The window builds with the menus.
cd ios && xcodegen generate
xcodebuild -project BotFleet.xcodeproj -scheme BotFleetMac -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

Native Mac UI is verified through code review and CI, per the repository rule.  New Thread… needs a harness (on This Mac without one the native engine keeps each bot to its main conversation), is off while the bot works or a room is selected, and a harness also refuses it when the workspace keeps one conversation per bot;  the refusal is shown where the sidebar shows fleet actions.

## On An Installed App

1. File › New Bot… (⌘N) adds a bot exactly as the sidebar's plus does, and is off when the sidebar's plus is off.
2. File › Open Data Folder opens the data folder itself in Finder, hidden folder or not.
3. File › Close Window (⌘W) still closes the window.
4. Help › BotFleet Documentation opens the repository in the default browser.
5. Select a bot that is idle and press ⌘T.  A new conversation opens on it and the window shows it, under Main Thread in the middle column.
6. With a room selected, a working bot, no harness, or a new conversation already on its way, New Thread… is off.
