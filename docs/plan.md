# Packet Mail: plan

Status: planning, agreed 2026-10-28. Nothing built yet.

## What it is

A phone app for iPhone and Android, released on both app stores, that gives packet radio BBS mail the feel of an ordinary email client: inbox, outbox, sent items, a bulletins browser and an address book. It hides how it reaches the BBS. The first connection type is LinBPQ (BPQMail) over the LAN; later ones could run over the packet network itself or talk to other BBS software. The experience is the same whichever connection is used.

## Decisions

| Area | Decision |
|---|---|
| Framework | Flutter, one codebase for both platforms |
| Licence | MPL-2.0 |
| How we talk to a BBS | As a user, the same way a person would at a terminal. Not as a forwarding partner, so no sysop setup is needed |
| LinBPQ ports | Both the telnet port and the FBB port (the cleaner machine-to-machine port QtTermTCP uses) |
| NTS traffic | Out of scope. Any type T message received shows as ordinary mail |
| Sync | The app keeps its own copy. Personal mail downloads when opened (default) or at every sync, the user's choice per connection; deleting kills on the BBS; Sent lives in the app |
| Identity | Separate from connections. One identity in v1 |
| Background sync | Later |
| Away from home | Documented as Tailscale; a one-line warning when the host isn't a private or Tailscale address |
| Several addresses | One connection holds an ordered list of addresses (host and port), for example home network then Tailscale. Each is tried in turn with a short connect timeout and the first that answers is used; a refused login does not move on. Port kind, BBS type and login stay per connection. Each login records the BBS's own callsign (LinBPQ: its `de CALL>` prompt; XRouter: its `CALL:ALIAS} Connected to PMS` banner). Two connections with the same BBS type, port kind, login and BBS callsign are offered once for merging, and never sync at once; the same login on two different BBSes is neither (#74) |
| Repo | `m0lte/packet-mail` on Tom's own account, not part of packet-net |
| App ID | `m0lte.packetmail` (Android doesn't allow hyphens; it can never change after first publish) |
| Demo BBS | Tom hosts a public one of his own hardened design, wire compatible with BPQ, reached through the LinBPQ driver's FBB port |

Fixed behaviour throughout: no settings beyond what is listed here. The exceptions are how personal mail downloads, which is a personal trade-off (see Sync rules), and where a reply is written.

Replies (Tom, 2026-11-11): a Settings switch chooses writing above or below the quoted mail (below unless changed). The reply screen offers how much of the original to quote: all, the first 5 lines ending in a `> [...]` line, the last 5 lines starting with a `> [...]` line, or none. It starts on the first 5 lines, since long quotes cost airtime, and remembers the last choice. Changing it leaves the writing alone, and it goes quiet once the quote itself has been edited. A forward always carries the whole message.

Your replies (feedback, 2026-12-08): a reply written in the app remembers the message it answers. That message's view lists the replies under its header, each with recipient, date and progress as Sent shows it (the BBS's forwarding status included), and opening one shows an "In reply to" link back. The link lives on the phone only and goes if the original is deleted. Replies the BBS lists but this phone did not send are not matched: subject and addressee can't tell apart the replies in a running conversation, and listings cut long subjects short.

Selecting several messages (Tom, 2026-11-23): a Select button in the list header, or a long-press on a row, starts select mode in the Inbox and Starred lists and in the bulletin lists (per category or area, and By date). Sent and Outbox have no select mode, since a sent item has nothing to do to it from the list. Each row shows a tick circle where its stamp is. The header shows the count with Select all (then Select none) and Cancel, and a bar along the bottom offers Delete, Mark read or Mark unread, and Star or Unstar, using the single-message paths. On a phone the bar takes the tab bar's place; on a wide window it replaces the sync line at the foot of the list pane and leaves the open message alone. Delete is immediate with one Undo for the whole batch. Any action, Cancel, back, a mailbox switch or a tab change ends select mode.

## Layers

From top to bottom:

1. **Screens.** Flutter UI only, no protocol knowledge.
2. **Mail store.** Local SQLite database (drift) holding messages, folders, contacts, subscriptions and outgoing queue. Everything the screens show comes from here, so the app works offline.
3. **Sync engine.** Runs a sync session over one connection: send the outbox, fetch new personal mail, fetch subscribed bulletins, apply pending kills and read marks. Same logic for every driver.
4. **Drivers.** One per BBS type. Each offers the same actions and says which it can't do.
5. **Transports.** A byte stream to the BBS. v1 is TCP. Later: AX.25 over Bluetooth KISS to a TNC, built on an ax25sdl Dart generator.

A **connection** is a driver plus a transport plus its settings.

### Driver actions

| Action | Notes |
|---|---|
| connect / log in | Uses the identity's callsign and the connection's login |
| list personal | Number, from, to, subject, date, size, status |
| list bulletins | Same, plus category, area and bulletin ID |
| read | Full text and headers by message number |
| send personal | To a full address |
| send bulletin | To a category at an area, with an optional bulletin ID |
| kill | Personal mail only |
| look up address | White Pages lookup of a callsign's home BBS, where the BBS supports it |
| disconnect | Clean logout |

Capability flags let the app hide what a driver can't do (for example, no White Pages lookup).

### LinBPQ driver

- Telnet port: answer the user and password prompts, then enter the BBS. Tom warns that real-world telnet logins have nuances around timing and line endings; the FBB port is the recommended default, and the telnet path is only tested against the test BBS so far.
- FBB port: send the user and password with no prompts, as QtTermTCP does.
- Turn paging off at the start of each session so listings arrive in full.
- Use the standard BPQMail commands for list (personal, new, bulletins), read, send personal, send bulletin and kill.
- Parse by recognising the BBS prompt, never by timing.
- All of the above to be confirmed against recorded real sessions before writing the parser (milestone 0).

### XRouter driver

Added 2026-10-29 (#49). XRouter's built-in mailbox (its PMS) over the node's telnet port: callsign and password prompts, then `PMS`. It has personal mail, bulletins, kill and White Pages like BPQMail, but takes no BID from a user, so the driver says it can't refuse a second copy and the sync engine checks the list of mail from us before resending. See docs/xrouter-protocol.md.

## Data model

- **Identity:** callsign, name, home BBS full address (for example `GB7RDG.#42.GBR.EURO`).
- **Connection:** display name, BBS type, host, port, port kind (telnet or FBB), login name, password (in the phone's secure storage, never in the database).
- **Message:** connection, BBS message number, type (personal, bulletin, traffic), from, to, address, subject, date, body, bulletin ID or message ID, local state (unread, read, starred, deleted pending kill).
- **Outgoing message:** recipients, subject, body, per-recipient status (queued, sent, failed with reason).
- **Contact:** callsign, name, home BBS full address, notes, where it came from (typed, received mail, White Pages).
- **Bulletin subscription:** category and area, each optional (so "all WX" or "everything at GBR").

## Sync rules

- **Additive everywhere** (Tom, 2026-10-28): every mailbox shows what the BBS lists, plus everything the phone has already downloaded, merged without duplicates. Downloaded messages and bulletins stay on the phone after the BBS drops them, until the user deletes them. Headers that were never downloaded go when the BBS stops listing them. Sent works the same way: the BBS's list of mail from us plus the phone's own copies.

- **Personal mail:** on BPQ, downloading a message is what marks it read on the BBS, so the user chooses, per connection, between:
  - **Download when opened** (the default): sync fetches the list only; opening a message downloads it, which marks it read on the BBS. The BBS's read marker stays true, but opening unread mail needs a connection.
  - **Download everything at sync:** mail is there to read offline, and the app keeps its own unread state; the BBS shows it read once the app has it.
  The connection screen explains the trade-off in a sentence or two. Messages already downloaded stay readable offline either way.
- **Deleting** kills the message on the BBS at the next sync and removes it from the app once confirmed.
- **Sent:** the BBS's list of mail from us (`L< OURCALL`, personal and bulletins) merged with the phone's own sent copies, matched on the BBS number recorded at send, then BID. Each copy shows its BBS status in plain words; bodies download on open.
- **Bulletins:** headers for everything listed; bodies for subscribed categories. Never killed on the BBS.
- **On the LAN** everything subscribed is fetched in one go. The sync engine fetches headers and bodies as separate steps, so a slow radio link can fetch bodies only when opened.
- **Over radio** sync lists headers only. Personal mail and subscribed bulletin bodies are not downloaded at sync, even when personal mail is set to download everything at sync; that setting applies to LAN. A body downloads when the message is opened, so bulletin bodies never download unless opened. The connection kind sets this, not a setting.
- **Sync** runs on opening the app, on pull-to-refresh and after sending.

## Addressing

- Understands the hierarchical form `CALL@BBS.#REGION.COUNTRY.CONTINENT`, for example `G8BPQ@GB7BPQ.#23.GBR.EURO`.
- Validates as you type: callsign shape, BBS callsign, the order of the parts, the `#` on regions, known country and continent codes.
- **Bare callsign:** looks it up in the address book, then White Pages, before sending. If it can't be resolved, the message is held in the outbox with a clear reason rather than sent unroutable.
- **Bulletin addresses** are a category at a flood area (`ALL@WW`, `WX@GBR`, `KEPS@EURO`, regional `#` areas). Compose offers a known list of each, plus free entry.
- **Address book** fills itself from the From lines of received mail and from White Pages answers. Entries you've edited are never overwritten.

## Screens

- **First run:** create the identity, then add a connection (type, host, port, login), with a "test connection" button.
- **Mailboxes:** Inbox, Outbox, Sent, Starred, Bulletins. Unread counts.
- **Message list:** from, subject, date, unread dot, swipe to delete or star.
- **Message view:** headers (with the full route on tap), body, reply, forward, add sender to contacts. A toggle switches between two presentations, and the choice is remembered:
  - **As sent:** monospace, exactly the lines the BBS delivered.
  - **Readable:** proportional font, hard-wrapped lines rejoined into paragraphs, quoted text shown as indented blocks, links and callsigns tappable. Blocks that look laid out (tables, ASCII art, columns of figures, lines with runs of spaces) stay monospace so they don't break.
- **Compose:** To with address book autocomplete and validation, subject with remaining characters, body. Personal or bulletin switch; bulletin mode swaps To for category and area pickers.
- **Bulletins browser:** grouped by category, then by area. Subscribe from any group. Headers-only entries show a "fetch" action. A third choice beside By category and By date, Subscribed (2026-11-23), lists only the bulletins a subscription covers, newest first; it appears once there is a subscription, and its count line and Mark all read apply to those bulletins alone.
- **Address book:** list, search, edit, "look up home BBS".
- **Connections:** list, add, edit, delete, last sync result.
- **Sync status:** a small bar showing what is happening and the last error in plain words.

## Compose rules

- **Plain ASCII on send.** Curly quotes, long dashes, ellipses and similar become their ASCII equivalents. Anything else unmappable is flagged before sending.
- **Line wrapping:** the body is wrapped to 72 characters on send. Packet mail is read on 80-column terminals, and 72 leaves room for a few levels of `> ` quoting before a reply overflows a line.
- **Subject:** capped at 59 characters (BPQMail silently cuts longer titles).
- **No CC.** Several recipients means one copy each. Sent shows it as one item with a status per recipient.
- **No attachments in v1.**
- **Reply:** quotes the original with `>` and prefixes `Re:`, once.

## Testing

- **Recorded sessions:** real LinBPQ sessions over both ports, saved as text and replayed against the driver in unit tests. Each new BBS type starts the same way.
- **Live container:** a LinBPQ container from the packet-net fork, run in CI, for end-to-end sync tests.
- **Address parser:** table-driven tests built from real addresses seen on GB7RDG.
- **Store:** sync engine tests against a fake driver, covering interrupted sessions and repeat syncs.

## Build and release

- GitHub Actions: Android builds on Linux, iOS on the macOS runner (no Mac needed).
- Store builds are signed in CI with secrets that Tom adds.
- Apple's reviewers need a BBS they can reach from the internet with a demo login. Tom's public demo BBS provides this, so the FBB port path must be solid by milestone 4.
- Privacy policy: the app collects nothing; data stays on the phone and the user's own BBS.

## Milestones

0. **Capture.** Record LinBPQ sessions on both ports covering every action. Confirm the prompts and command set.
1. **Core.** Data model, store, address parser, LinBPQ driver against recordings, sync engine. No UI beyond a debug screen.
2. **Mail client.** First run, connections, Inbox, Outbox, Sent, message view, compose, delete and star.
3. **Bulletins and contacts.** Bulletins browser, subscriptions, address book, White Pages lookup.
4. **Release.** Store listings, demo BBS, privacy policy, TestFlight and Play internal testing, then public release.

## Later

- Background sync and notifications.
- Packet radio transport over Bluetooth KISS, via an ax25sdl Dart generator.
- Drivers for other BBS software (FBB, JNOS and others).
- More than one identity.
- Attachments, if a sensible on-air format is chosen.

## Open questions

None at present.
