# Let agents use the Mac and receive phone data

[Mac overview](mac.md) · [Phone services](phone-services.md) · [Server](server.md) · [Meeting handoff](mac-meetings.md)

## MAC-23 · One connection for Apple apps

**Relayed · Mac §2441, 2456, 2484. User · Mac §2671.** Give every T3 environment one Automation connection for Calendar, Reminders and Contacts. Replace separate helpers with direct access through the Mac. Both Macs run the full app so someone sitting down at either can use hotkeys and dictation. The earlier server-only plan was withdrawn.

**Current · Mac §2669, 2685–2694.** The app must be running and have the relevant macOS permissions. Local clients connect on the same Mac. Only the designated remote-access Mac also serves the private network. Require authentication even for status checks. Never listen on all interfaces. A single hidden machine choice starts from the computer name and can be overridden. Older grouped endpoints can coexist with one registered Automation service.

| Request | What the agent can rely on |
| --- | --- |
| Find calendars or events | List calendars quickly without scanning years of events. Read or change events. Read attendees, reject attendee edits |
| Interpret times | A meeting at 17:00 in its own zone can appear at 21:00 locally. Use the absolute time for conversion. All-day dates omit absolute timestamps. A date-only query end includes that day |
| Manage reminders | Work with lists and tasks. Checklist entries are stored in notes. They are not native nested reminders |
| Work with contacts | Search, list, look up, create, change and delete contacts. Inspect groups and their members |
| Check meeting status | Read-only `meeting_status` for the queried Mac (`machine`). `inMeeting` is `true` when either the meeting detector sees an active call or a meeting recording is running, including manual recordings when detection misses a call. `false` only when the detector is available and neither is active. `status: "unavailable"` (`available: false`, `inMeeting: null`) is distinct from `false` and must not be treated as not in a meeting |

## MAC-24 · Avoid duplicate phone reminders

**Relayed · Mobile §2227. Current workflow · Mobile §2276, 2764.** A reminder request in English or Russian goes to the designated Reminders inbox. Use the phone's time and offset for a concrete first due time. Preserve requested repeats. Independent nudges by the reminder app are no reason to add recurrence.

Check for duplicates first. Use the preferred Mac, falling back only before a write could have happened. If a connection drops after submission, reconcile before acting again. Verify the saved identity, list, title, due time and repeat. Report uncertainty instead of claiming success. See [Phone services](phone-services.md) for the complete request flow.

**Repeat rules.** Set a timed daily, weekly, monthly or yearly repeat on creation. Choose an interval and optionally end by date or count. Weekly selections must include the first due weekday. Do not silently turn an unsupported repeat into a one-off.

**Acrux live · Flame pending · 30 Dec 2026 · `aa46ab4`.** On Acrux, the live check created a weekly INBOX reminder, read it by ID, verified the UTC due time, weekday and two-occurrence limit, then deleted it by ID and confirmed it was gone. Acrux rejected `recurrenceRules` as an input field without creating a reminder. Developer ID signing on Acrux timed out after 30 seconds before transfer. Flame still runs the previous version without `recurrence`.

## MAC-25 · Keep shared skills discoverable

**Relayed · Mac §1870. User check · Mac §1957.** Link skills into both shared agent and Claude collections at startup and whenever sources change. Use native file events, no repeated scans, copies, settings screen or forced agent restarts.

**Current · Mac §1907, 1962.** Discover only immediate skill folders with a SKILL.md entry, including linked folders. The primary collection wins. Extra linked collections follow alphabetically by link name. Report collisions. Follow relative links, watch their targets and recover when a broken target appears. A folder created before its entry file must become available when that file arrives.

Reuse equivalent links. On rename or removal, update only links the app owns, even after restart. Preserve unrelated files, hidden entries and other tools' synced folders. Antigravity inherits the shared links. A running agent can still cache its old list. The server has its own distribution path for phone instructions.

## MAC-26 · Keep connections and settings through updates

**User · Mac §559–562, 1189–1209, 1509–1536, 1823–1828, 2826, 2907–2908, 3024–3030, 3167.** Keep speech credentials, spelling hints, form values and personal prompts out of public source. Use direct private sync across Macs instead of a setup link into public dotfiles. Keep a local speech key usable when the password manager is locked. Avoid repeated approval dialogs after rebuilding. Carry forward existing T3 authorization when possible.

**Current · Mac §1851, 2887, 3022, 3175.** The Mac's outgoing T3 meeting connection is separate from incoming Apple-app access. Keep its authorization local and owner-only. Moving storage without migrating the existing authorization previously broke filing. Verify the connection before calling migration complete. A reconnect can restore delivery without another transcription.

**Relayed · Mac §3099.** Build on the designated build Mac and sign there with a **Developer ID Application** certificate. Copy the signed app to the other Mac. Verify its signature there before replacing the running copy. Never sign on the destination Mac. Protect active recordings. Stop cleanly if signing stalls. Verify access locally and from the authorized remote environment afterward. **Open · Mac §3119, 3149.** The build prefers Developer ID but can fall back to local signing. The reported signing attempt timed out and a later local build used the previous identity. Developer ID rollout to both Macs remains unverified.

## MAC-27 · Stage completed Health days privately

**Relayed goal · Mobile §0. User · Mobile §193, 3034.** Replace the paid exporter while keeping compatible daily records. The phone sends directly to the always-on server. The original phone-to-cloud-folder plan was dropped. The Mac receives days from the server. It does not collect measurements itself.

**Reported working · Mobile §3051–3059, 3100, 3118, 3135–3137.** Upload and private Mac staging were observed. The existing LifeBase writer still supplies the daily log. **A staged day is not a logged day.**

**Current staging design · 25 Dec 2026.** A separate helper checks at login and hourly while logged in. Read only the explicitly paired installation. A replacement installation gets a separate destination. Accept complete days only in the staging inbox. Recheck dates against phone midnight and refresh after a Mac time-zone change. Preserve newer local copies and unrelated files. Missing remote data must not erase local days. Skip unchanged days and replace valid changed days as a whole. Keep measurements and device identifiers out of logs.

**Source only · 25 Dec 2026.** The [Mac helper](../mac-health-pull.md) keeps today’s partial snapshot for Chief outside the complete-day inbox. Use the phone’s date and check freshness before answering. A missing phone or a bad day fails the check. Other readable days can still arrive. A private status file records the last attempt, last success and error categories without measurements or phone identifiers. This change has not been installed.

**Open.** Before changing writers, compare historical coverage, stop competing writes and decide how to reprocess late Watch corrections. LifeBase can skip a day it already logged. A successful check may have found nothing to transfer.

Evidence includes MCPEventKitProvider, MCPContactsProvider, MCPMeetingProvider, MCPServerTests, MCPMeetingProviderTests, ReminderRepeatTests, SkillSyncTests and the [phone services spec](phone-services.md).
