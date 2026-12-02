---
name: outlook
description: "Read and write the Outlook calendar and mail on Windows through classic Outlook (COM): list and inspect meetings, find free time, create, change, cancel or reschedule appointments and meetings, send invitations, accept or decline invitations, list, search and read mail, save attachments, draft, send, reply to and forward mail. Use on Windows or WSL when the user asks to do something in Outlook, check or answer mail, or change their calendar. Not available on macOS or Linux."
---

# Outlook (Windows, COM)

## Overview

`outlook.ps1` drives **classic Outlook** through its COM object model, so it sees the user's live mailbox and calendar (Outlook's local cache, synced before reading) and can change them. Windows only; from WSL or Git Bash run it through `outlook.sh`, which calls `powershell.exe` and converts path arguments.

| | |
|---|---|
| Requires | Windows, Windows PowerShell 5.1 (built in), classic Outlook installed and signed in once |
| Works when | the user runs the new Outlook app instead; the script starts classic Outlook in the background (see How it Starts Outlook) |
| Output | JSON on stdout; errors as `{"success":false,"error":"..."}` on stderr |
| Exit codes | 0 ok · 1 general · 2 Outlook unavailable · 3 validation (bad option, missing confirmation flag, unsafe edit) |

Relation to `outlook-calendar`: that skill reads exported or published calendar files and works on every OS but is read-only. On Windows with classic Outlook, this skill is the one to use for anything that writes, for mail, and for up-to-the-minute calendar answers.

## Safety Rules

1. **Reading is free.** Listing events, reading mail, and saving messages or attachments into a folder the user named need no confirmation.
2. **Every write needs the user's explicit OK first.** Before running a write command, show what will happen: the action, subject, time, recipients or attendees, and body. Run it only after the user agrees. A "yes" covers that one action only.
   Exception: `mail-mark` (categories, flags, read state) changes only the user's own mailbox and emails nobody, so the user may authorize it once for a whole workflow (for example "tag every message you archive with WM-archived"). Stay within the categories and flags that authorization names.
3. **Anything that emails other people needs `-Send`.** Every command that would send an invitation, update, cancellation, response or mail (including `mail-send`) fails with exit 3 unless `-Send` is given, or `-Display` to open it in Outlook for the user to send. Never add `-Send` without that confirmation.
4. **Recurring items need a scope.** Updating, deleting or responding to a recurring series requires `-Occurrence <start>` (one instance) or `-Series` (all), not both. Ask the user which one when it is not obvious.
5. **Prefer drafts when unsure.** `mail-draft`, `mail-reply` and `mail-forward` save a draft by default; the user can review it in Outlook, then send it with `mail-send -Id <id> -Send`.
6. **Relay the Outbox warning.** When a run starts classic Outlook and its Outbox already held messages, the output carries a warning listing them. Tell the user which messages they are, and explain that this is classic Outlook's own behavior: it sends whatever the user had already queued in its Outbox as soon as it connects to the server. The skill neither created nor sent them and cannot hold them back. Drafts are never sent this way.
7. Mail and meeting content is private. Use it only to answer the user; do not paste it into chats, tickets or web pages unless asked.

## Running

```bash
O="${CLAUDE_PLUGIN_ROOT}/skills/outlook/outlook.sh"   # WSL or Git Bash
$O status
```

In a Windows PowerShell host: `powershell -NoProfile -ExecutionPolicy Bypass -File <plugin>\skills\outlook\outlook.ps1 status`.

Options are PowerShell-style (`-Name value`, switches without a value). Dates are local time: `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM`. Lists (`-To`, `-Required`, `-Attach`, ...) are separated by `;`. Put any body text in a UTF-8 file (`-BodyFile`) or pipe it (`-BodyStdin`); do not pass long or multi-line text as an argument.

Always run `date` first when the user says "today", "tomorrow" or a weekday.

## Calendar

Appointments and meetings are the same item: an item with attendees is a meeting.

| Command | Does | Key options |
|---------|------|-------------|
| `events` | List items overlapping a range (recurring ones expanded) | `-Start`, `-End` (inclusive dates; default today), `-Details` (attendees, 300-char body, meeting link), `-IncludeCancelled` |
| `event` | Full details of one item | `-Id`, `-Occurrence` |
| `event-create` | New appointment; with attendees, a meeting invitation | `-Subject`, `-Start`, `-End` (default 30 min), `-AllDay`, `-Location`, `-BodyFile`/`-BodyStdin`, `-Required`, `-Optional`, `-ShowAs`, `-Reminder`, `-Categories`, `-Repeat`, `-RepeatUntil`/`-RepeatCount`, `-Send` or `-Display` |
| `event-update` | Change an item you own; sends an update when it has attendees | `-Id`, `-Occurrence`/`-Series`, the create fields, `-RemoveAttendees`, `-Send` or `-Display` |
| `event-delete` | Delete; for your meeting with attendees, cancel it and notify them | `-Id`, `-Occurrence`/`-Series`, `-Send` |
| `event-respond` | Accept, tentatively accept or decline someone else's meeting; the organizer is notified | `-Id`, `-Occurrence`/`-Series`, `-Response accept\|tentative\|decline`, `-BodyFile` (comment), `-Send` (required) |

- `-ShowAs`: `free`, `tentative`, `busy`, `oof`, `workingElsewhere`. `-Reminder`: minutes, or `none`.
- `-Repeat`: `daily`, `weekdays`, `weekly` (on the start's weekday), `monthly` (on the start's day); needs `-RepeatUntil` or `-RepeatCount`.
- `-AllDay` with `-Start 2026-12-24 -End 2026-12-26` covers the 24th to the 26th inclusive.
- Each event has `id`; recurring ones also have `occurrence` (that instance's start). Pass both to act on one instance.
- Events you were invited to cannot be edited or deleted here; respond with `decline` instead.
- `event-update` will not remove every attendee of a meeting; cancel it with `event-delete -Send` instead.
- For availability, treat `busy`, `oof` and `tentative` as occupied; `free` and `workingElsewhere` as available.

```bash
$O events -Start 2026-12-01 -End 2026-12-05
$O event -Id <id> -Occurrence 2026-12-03T10:30
$O event-create -Subject "Focus time" -Start 2026-12-04T14:00 -End 2026-12-04T16:00 -ShowAs busy -Reminder none
$O event-create -Subject "Design review" -Start 2026-12-08T10:00 -End 2026-12-08T11:00 \
  -Required "a@example.com;b@example.com" -Location "Room 3" -BodyFile agenda.txt -Send
$O event-update -Id <id> -Occurrence 2026-12-10T09:30 -Start 2026-12-10T10:00     # move one instance
$O event-delete -Id <id> -Series -Send                                            # cancel a series you organize
$O event-respond -Id <id> -Response tentative -Send
```

### Teams links

COM cannot add a Teams meeting by itself. For a meeting that needs a Teams link, use `event-create ... -Display`: the Outlook window opens, the Teams add-in adds the link (when it is set to do so for all meetings), and the body is inserted after the add-in has run. The user then checks it and clicks Send.

### Known limit: single-occurrence subject and location

Outlook stores a single occurrence's subject and location in the series' recurrence data using the ANSI code page, and some non-ASCII values corrupt the whole series so it can no longer be opened or deleted. `event-update -Occurrence` therefore refuses a non-ASCII `-Subject` or `-Location` (exit 3). Moving an occurrence, changing its body, show-as or reminder is safe. To rename one instance in Chinese, ask the user to do it in Outlook, or change the whole series.

## Mail

| Command | Does | Key options |
|---------|------|-------------|
| `mail-list` | Newest first | `-Folder` (`inbox` default, `sent`, `drafts`, `deleted`, `junk`, `outbox`, or a path like `Inbox/Projects`), `-Top` (20), `-Unread`, `-Since`, `-Until` (inclusive; a value with a time is an exact bound), `-From` (sender name contains; external senders also by address), `-Query` (subject or body contains), `-Category` (has all of these), `-ExcludeCategory` (has none of these), `-Flagged` |
| `mail-read` | Full message: recipients, body, attachment list | `-Id` or `-MessageId`, `-SaveAttachments <folder>` (existing files are skipped; `saved` lists Windows paths, convert with `wslpath -u` in WSL) |
| `mail-save` | Save the whole message as a file | `-Id` or `-MessageId`, `-SaveTo <folder or file>`, `-Format msg\|mht\|html\|txt` (default `msg`). A folder gets `<yyyyMMdd-HHmm> <subject>.<ext>`; an existing file is never overwritten (exit 3) |
| `mail-mark` | Change categories, flag or read state | `-Id` or `-MessageId`, `-AddCategories`, `-RemoveCategories`, `-Flag` / `-Unflag` / `-FlagComplete`, `-MarkRead` / `-MarkUnread`. New category names are added to Outlook's category list |
| `mail-draft` | Save a new draft | `-To`, `-Cc`, `-Bcc`, `-Subject`, `-BodyFile`/`-BodyStdin`, `-Html`, `-Attach`, or `-Display` |
| `mail-send` | Send a new message, or an existing draft as it is with `-Id` | same as `mail-draft`, or `-Id`; `-Send` (required) or `-Display` |
| `mail-reply` | Reply (`-All` for reply-all); text goes above the quoted message | `-Id`, `-BodyFile`/`-BodyStdin`, `-Cc`, `-Attach`, `-Send` or `-Display` (default: draft) |
| `mail-forward` | Forward | `-Id`, `-To`, `-Cc`, `-BodyFile`/`-BodyStdin`, `-Attach`, `-Send` or `-Display` (default: draft) |

- Body files are plain text unless `-Html`. Replies and forwards keep Outlook's formatting and signature.
- Recipients are resolved against the address book before sending; an unknown name fails with exit 3 and the names that did not resolve.
- Each message in `mail-list`, `mail-read`, `mail-save` and `mail-mark` output carries: `id`, `messageId`, `kind` (message class), `received`, `from`, `fromEmail`, `to`, `subject`, `unread`, `attachments` (count), `categories` (list), `flag` (`none`, `flagged`, `complete`), `importance`, `conversation`.
- `fromEmail` is the SMTP address; it is `null` for senders without one (for example disabled accounts).
- **Track messages by `messageId`, not `id`.** `id` (the Outlook EntryID) changes when the message is moved to another folder; `messageId` (the Internet Message-ID) does not. Commands that take `-Id` also accept `-MessageId`, looked up in `-Folder` (default `inbox`). Drafts and some system messages have no `messageId`.
- `mail-save` cannot write `.eml`: Outlook's object model has no such format. `.msg` keeps the message complete (headers, body, attachments) and is readable by the read-email skill.

```bash
$O mail-list -Unread -Top 10
$O mail-list -Query "invoice" -Since 2026-11-01
$O mail-read -Id <id> -SaveAttachments "$HOME/Downloads"
$O mail-list -Category "To archive" -ExcludeCategory "Archived" -Top 50
$O mail-save -MessageId "<...@...>" -SaveTo ./raw
$O mail-mark -MessageId "<...@...>" -AddCategories "Archived"
$O mail-reply -Id <id> -BodyFile reply.txt                  # draft
$O mail-send -Id <draft id> -Send                           # after the user approves the draft
```

## How it Starts Outlook

- If classic Outlook is already running, the script attaches to it.
- Otherwise it starts it in the background. When the user has switched to the new Outlook app (`UseNewOutlook = 1` under `HKCU\Software\Microsoft\Office\16.0\Outlook\Preferences`), COM activation fails, so the script sets that value to 0 for the moment the classic process is created and restores it to 1 immediately, in a `finally` block. The new Outlook app keeps running and is not affected.
- A freshly started classic Outlook serves whatever its cache held when it last ran, so before reading the script waits until Outlook has connected to the server (a cold start takes about 5 seconds), runs Send/Receive and waits for it to finish (`-NoSync` skips this). If Outlook cannot connect within 45 seconds, reads fail with exit 2 instead of returning stale data. If classic Outlook was not already open, it runs only for the duration of the command and exits afterwards. After sending, it also waits so the message leaves before the background Outlook exits.
- Send/Receive only submits the Outbox (messages the user already clicked Send on); the Drafts folder is never sent. Classic Outlook submits its Outbox on connecting anyway, so the script checks the Outbox right after starting Outlook and reports anything there as a warning (see Safety Rules).
- `status` shows the version, store, whether this run started Outlook and the current `UseNewOutlook` value.

## Troubleshooting

| Issue | Cause / Solution |
|-------|------------------|
| `Cannot start classic Outlook over COM ... 80080005` (exit 2) | Classic Outlook is not installed, or it has never been set up with a profile → install it and sign in once |
| `useNewOutlook` shows 0 after a run | The run was killed between the two registry writes → set the value back to 1, or turn on the New Outlook toggle in classic Outlook |
| Warning `Send/Receive ... could not be awaited` | Outlook's interop assembly is missing; data may be a few minutes old → re-run, or open classic Outlook once |
| Error `Classic Outlook did not connect to the server within 45 s` (exit 2) | No network, VPN down, or the server is slow → retry later; `-NoSync` reads the possibly stale cache |
| Mail or events look days old | The background Outlook had not synced; re-run without `-NoSync` |
| A security prompt appears in Outlook | Antivirus status is unknown to Outlook, so it guards address access → the user allows it, or IT registers the antivirus |
| `This is a recurring series: pass -Occurrence ...` | Choose one instance (`-Occurrence <start>`) or the whole series (`-Series`) |
| `Cannot resolve recipient(s)` | Use full email addresses |
| Not on Windows | This skill needs Windows; on macOS or Linux use `outlook-calendar` for reading the calendar |
