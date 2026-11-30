# Other Conversations In The Mac Window

BF-2727.   A bot keeps one active conversation and may hold others that were opened on the phone or the web.   The Mac window lists those others in its middle column, under the Main Thread row, newest first.   Choosing one shows its transcript.

Reading is passive.   The bot's active conversation, the turn running in it and the bot's routing are never moved by what the window shows, and the page stays live through the same message frames every conversation gets.   While another conversation is on screen a bar names it and offers two ways on:  back to the active conversation, or, where a harness can move it and the bot is idle, Switch to This Conversation.  The composer stays, and a send from there follows that conversation (BF-2727, the send half):  while the bot works the harness queues the message on the conversation on screen and the window lists it as waiting, with Take Back;  when the bot is idle the conversation becomes the active one first, then the message goes as an ordinary send.  On This Mac without a harness, File › New Thread… opens a second conversation in the native store.  A message sent from its composer runs in that conversation and keeps Main Thread’s transcript separate.  The composer keeps a draft editable during an active turn and enables Send when the native bot is idle.   The first page is read from the native store there, and from `GET /api/threads/:threadId/messages` on every other route, through the owner gate when a server is shown.

## Isolated Recipe

Run on a Mac with the repository's Swift toolchain:

```sh
# The list, its order, its names and what counts as another conversation.
swift test --package-path ios --filter 'MacThreadListTests'

# The store's page pin that keeps a read conversation through a roster refresh.
swift test --package-path ios --filter 'ThreadViewTests'

# Where a send goes from another conversation, and the client's
# per-context route with the harness's queued answer.
swift test --package-path ios --filter 'MacThreadListTests|TaskSafetyClientTests'

# Native New Thread, separate transcripts, and turn cancellation.
swift test --package-path ios --filter 'NativeDesktop(Chat(Service)?|FleetSource)Tests'

# The window builds with the list, the bar, the composer and the waiting lines.
cd ios && xcodegen generate
xcodebuild -project BotFleet.xcodeproj -scheme BotFleetMac -configuration Debug \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

The harness cases use fixture responses, and the native cases use temporary SQLite stores and fixture engines.  Native Mac UI is verified through code review and CI.

### Expected Evidence

- `MacThreadListTests` passes twelve cases:  other conversations newest first with the active one left out, a conversation with no activity placed by when it was opened, two with the same moment keeping their id order, one conversation or none listing nothing, the list never changing the bot, an unnamed conversation reading as Untitled Thread, only the active bot's other conversations counting, what the roster still lists (so a removed conversation takes the window back), and when a page is read (so a failed first page is retried).
- `ThreadViewTests` passes twenty cases, including the ones that keep a read page through a re-hydrate and drop it when its conversation is gone.
- `MacThreadListTests` covers the send route too (a working bot queues, an idle bot switches first, the shared harness route leaves native routing to the Mac window), and `TaskSafetyClientTests` checks that a send into another conversation takes `POST /api/bots/:id/threads/:threadId/messages` and reads the harness's queued answer.
- The native fixture creates a second conversation, reopens its SQLite store, and verifies that sending there only changes that conversation’s transcript.
- The unsigned `BotFleetMac` build succeeds.

## On An Installed App

1. Give a bot a second conversation from the phone or the web, and start a turn in the first.
2. Select the bot in the Mac window.   Its middle column lists the second conversation under Main Thread.
3. Choose it.  The transcript and composer open below the conversation name.  If the page could not be read, the bar says so and offers Try Again.
4. The first conversation keeps streaming.   Return with Back to Active Conversation or the Main Thread row; the bot is still working there.
5. Once the bot is idle, choose the other conversation again and use Switch to This Conversation.   It becomes the active one and the composer is back.
6. With the other conversation on screen, use Fleet › Stop Active Turn.  The turn in the bot's active conversation stops, on a harness and on This Mac without one.
7. Delete the other conversation from the phone or the web while it is on screen.  At the next roster refresh the window returns to the active conversation.
8. With the bot still working and the other conversation on screen, type a message and send it.  It appears at once as a line waiting in this conversation, with Take Back;  the bot's active conversation keeps streaming, and the message runs when that turn ends.
9. Take Back removes a waiting line before it runs.
10. With the bot idle, send from the other conversation.  It becomes the bot's active conversation, the bar goes away, and the message goes as an ordinary send.
11. On This Mac without a harness, create a conversation with File › New Thread… while the selected bot is idle.  Send from the new conversation, confirm the reply stays there, and return to Main Thread.  Reopen the app and confirm both conversations are available with their own messages.
12. Reconnect to the same host while the first page of an other conversation is in flight.  The conversation stays selected, and the new connection loads its page.  Stop a turn from the composer or Fleet menu and confirm the stop applies to the turn that was selected.
