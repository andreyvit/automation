# Automation Server

The server lets the owner reach the same conversations from a phone or Telegram. It stays online when the notebook sleeps. **A conversation on the notebook still needs the notebook awake.** T3 runs the agents. The server remembers where each request belongs and helps the caller recover after a disconnect.

[Access](#access) · [Delivery](#delivery) · [Integrations](#integrations) · [Operations](#operations)

References identify conversation and message position. **Owner** includes decisions explicitly relayed on the owner's behalf, marked *relayed*. **Current** describes the design in the checkout. **Verified** describes reported checks through Dec 25, 2026. Limits and timings labeled as defaults can change. Storage, transport, language and process layout can change while preserving these outcomes.

## Access

### SRV-01 · Keep the bridge private

**Owner** (Server §0 *relayed*, §134 direct) chose a self-hosted service instead of T3 Connect because of trust concerns. Keep Telegram available alongside Mobile. The owner allows private credentials and short-lived pending messages there. A short restart should not lose a request. A sleeping computer should not leave a private message waiting indefinitely.

**Current** (Server §65–85, §208, §502–530). Use a private network and authenticate each caller. The phone service is optional. It exposes a simple reachability check without revealing conversations or service details. Keep administration, pairing-code creation, detailed status and incoming event hooks off that interface. Separate phone access, privileged agent tools, alert senders and operator access. An alert sender cannot read a conversation with its sending credential.

The server pairs independently with each T3 host, verifies its identity and capabilities, renews access as needed and requires a new pairing after revocation or an unrecoverable lapse. The team chose renewable access for unattended operation, author attribution and live replies. Agent tools and the Mac's own outbound connection are separate.

### SRV-02 · Enroll once, refresh separately

**Owner** (Mobile §914–957, §1264–1281). Avoid hardcoded settings, routine import of a large secret bundle and a second T3 pairing. The server is the single source for setup. A second request during rare setup is worth keeping configuration in one place.

**Current and verified on test destinations** (Mobile §927–977, §1188–1312, Server §486–552).

1. An operator or agent creates a short code privately on the server. The owner confirms the host and scans a link or enters the code. Only one code works at a time. Current defaults are eight characters, ignoring case, spaces and hyphens, two minutes, five wrong guesses, then a one-minute lockout. Replacement, restart or successful use invalidates it.
2. The phone identifies the installation and device. Exactly one redemption can succeed. Return only the matching installation identity and a new device credential. Store only its digest on the server. Re-enrolling the same installation invalidates its old credential. If the response is lost, obtain a fresh code instead of blindly retrying.
3. Save the credential securely before fetching settings. A failed download resumes with that credential. Reject redirects, a different server or a mismatched credential. Keep credentials out of caches and error messages.
4. **Sync Config from Server** refreshes ordered agents, voices and required provider settings and keys. The server still requires `maxWords` in its configuration. Phone source after `cd7b808` ignores that field. Never give the paired phone T3 credentials or internal destinations. Keep the last working setup on failure. A late refresh cannot replace newer enrollment, redirect a draft or disrupt an active turn. Preserve retry identities and refresh shortcuts. Manual import is an advanced fallback.

**Gap** (Server §1235). No self-service removal endpoint was reported. Replacing one installation's credential does not revoke another installation.

### SRV-03 · Select known conversations

**Owner** (Mobile §1249, §1322–1348, §2684–2739, §3297, *relayed* §3364–3412). Use existing conversations and stable agent identities. The owner added Meals immediately after Chief on the phone (Chief relay, 25 December 2026 at 18:31 Tbilisi). See [VC3](voice-modes-and-chat.md#vc3--start-or-switch) for the picker order in build 20. Keep the order stable across use. The phone selects an agent from the supplied list. It cannot enter arbitrary thread addresses. Phone-only additions must neither change Telegram commands nor override shared routes.

**Verified** (Server §554–574, §773–857). Chief uses the main notebook conversation for local access. Therapy runs on the always-on server. Each has its own destination even if the other is unavailable. Both channels share those routes. Later phone additions supersede the original two test profiles. Check each destination privately before exposing it. Read access alone does not prove that every agent tool works.

**Superseded** (Server §175–180, §367–388, Mobile §1322–1348). The owner rejected a full round-trip migration rehearsal in favor of stopping the old chats and starting fresh. Later the owner chose the split above over moving both. A move can change links, leave the original read-only, lose attachments and disable schedules. If a destination changes, check its tools, references and scheduled work. No instruction remains here to move Chief or recreate its four schedules.

## Delivery

### SRV-04 · One personal Telegram bot

**Owner** (Server §92, §426–431) chose one switchable bot and reused an existing registration. Keep the unrelated live bot separate. Only the configured owner in their private chat can send work. Do not feed group or channel posts into a private conversation.

**Current** (Server §193–208, §228–244, §292–312, §353–360, §461–469).

- Start on Chief. `/therapy` and `/chief` change the destination until changed again, including across restarts. A command followed by text switches and sends. `/where` reports the selection. Label replies by destination.
- While Therapy is selected, replying to an older labeled Chief answer goes to Chief once. The next ordinary message still goes to Therapy. Unknown commands, unmapped replies and conflicting directions get an explanation without forwarding.
- Accept text, photos, photo albums and voice notes. Tell the owner when a format is unsupported. Voice audio goes to an external transcription service, currently ElevenLabs. Fix the destination before transcription or download. A slow note cannot block another conversation. Preserve arrival order within a destination and queue behind its active turn.
- Treat an album as one request. Current limits are ten photos and one quiet second to finish grouping. Reject the whole pending album if a later caption changes or obscures the route. Never leak the first photo to the earlier destination.
- **Verified** with disposable conversations for switching, quoted replies, text, voice and photos. A TEST label still sends real data.

### SRV-05 · Recover without duplicate messages

**Current** (Server §199–208, §271–280, §304–335). Save pending Telegram work before acknowledging intake. Allow five minutes for media preparation, then a separate 90 seconds for submission retries by default. Keep the same request identity, content and destination. Reconcile uncertain acceptance with T3. Save the accepted run reference before discarding the payload. Resume following that run after restart.

Return only the matching answer. If input is needed, direct the owner to answer in T3. Report interruption, failure or expiry. When the answer has left recent history, recover status and provide a conversation link. Do not forward unrelated turns or scheduled briefs.

Retry only a clearly rejected part of a long reply or a failed connection, for up to 90 seconds by default. If Telegram may have received a reply before a timeout or crash, warn the owner to check T3 instead of repeating private text. The warning may also fail during an outage. Keep a protected failure count.

### SRV-06 · Phone messages steer immediately

**Owner** (Mobile §2788, Server *relayed* §859) rejected waiting behind active work on the phone. Submit as the user immediately. If the agent is working, add the message to that turn. Telegram retains its queue.

**Current** (Server §532–552, §870–898, Mobile §2166–2199, §2799–2819). Reserve a receipt per installation and command before dispatch. A retry must identify the same message, text, agent and destination. Reject conflicting reuse, including after a route change. Two corrections can have different message IDs and share one run. Each submission stays independently retryable. Only the original installation and agent can follow that run through the phone service. A delayed retry cannot restore an older request's permission to open something.

Distinguish submission, acceptance, progress and final outcome. A failed request alone cannot establish that a host is asleep. Keep unsent work recoverable. Follow even a legacy queued result. Ignore empty keepalives. On disconnect resume the same run for its answer or failure. Stopping a subscription leaves the agent running.

**Build 34 outbox · Mobile and Server agreement, 31 Dec 2026. Server live on Skiros at `7d55886`. Phone installation pending.** With the [opt-in receipt](../mobile-server-contract.md#build-34-acceptance-receipt-text-and-photos), mark text or a photo accepted once T3 confirms dispatch with a positive sequence, even if the run lookup fails or the steer has left recent history. This keeps delivered messages from getting stuck in the outbox. The phone can match the history ID and retry the same command to recover the run. A lost dispatch response proves nothing. Older clients keep the previous dispatch response. Allow a minute for slow uploads. A timeout leaves the message retryable instead of reporting an invalid payload. Once the server reserves a validated message, it can finish dispatch and save the receipt after a disconnect. Stop ends listening and playback. Discarding a photo stops retries. Neither recalls a submission.

Page events also leave the server queue on confirmed acceptance because they need no reply.

**Direct photos · Owner via Mobile, 25 Dec 2026 at 16:33. Server live, phone delivery unverified.** After the user confirms a camera or library photo, send it to the selected agent as part of the message. Steer an active turn as usual. A retry must include the same image so it cannot silently replace the original. Keep attachment bytes and metadata out of server diagnostics. T3 and its provider may retain the photo. Synthetic checks covered attachment delivery and recovery after a lost acknowledgement.

**Delayed photos · Mobile outbox request, 25 Dec 2026. Server live, phone verification pending.** A bot can move to another conversation while a confirmed photo waits offline. The phone saves the opaque route ID at confirmation. The server rejects a changed destination even on the first send, before reserving the command or uploading the image. Ask for confirmation again before sending to a different destination. Older clients that omit the ID retain their previous behavior.

### SRV-07 · Refresh history without replaying it

**Andrey via Mobile, 26 Dec 2026, 13:45 · Implemented for build 23.** Send a working flag even when the conversation text stays unchanged. Include unfinished delegates and awaited background work after the parent replies. Exclude detached monitors, held requests and prompts that need the user. This lets the phone resume waiting ticks after a spoken update.

**Owner** (Mobile §1373, §3023, §3835, §3915) wants recent messages on relaunch, clean conversation text and fresh replies from other sources. **Current** (Server §836–857, §1046–1128, §1158–1261, Mobile §3855–4145).

- For the visible foreground conversation, return the latest 20 visible messages by default, oldest first. Look past pages of scheduled activity. Subscribe to changes, combine bursts and stop when hidden or switched. Include settled progress, partial answers, distinct finals and later independent replies. Hide voice instructions, internal callbacks, scheduled prompts, tools and nested agent work.
- Give the same message the same identity in submission, progress, completion and history. History owns displayed text. A combined answer can end with a separate display-only message. Keep earlier spoken answers visible.
- Identify genuine new replies separately from changes to displayed text. That indication may arrive after an identical snapshot. Initial load, reconnect and corrections are silent. Never repeat actions from history. Suppress duplicate speech through the last message covered by the active completion, then allow later replies even in the same run.

**Verified** (Server §1261). Initial, reconnect and older-client views matched, with no fresh replies on reconnect. The server check used synthetic events for new delivery. See [voice modes and chat](voice-modes-and-chat.md) for playback and drafts.

**Mobile request, 26 Dec 2026 · Build 21 protocol.** Publish an open freeform question separately from history, including changes when the messages stay the same. Keep the run open for clients that opt in. Verify the conversation and exact current question before submitting the answer. For a block with several questions, put the complete response in the first field and refer back to it from the others. Never treat dictation as an approval, secret or restricted choice. Preserve existing behavior for older clients and Telegram.

## Integrations

### SRV-08 · Private events and scheduled work

**Owner, relayed** (Server §0). Support incoming events and recurring work without a public T3 service. **Current** (Server §208, §304–312, §353). An operator fixes each event's destination, task and permitted fields. Authenticate the sender separately per route, check freshness and reject missing, duplicate, extra or mistyped fields. Treat values as untrusted data. For example, a build title can describe a build but cannot change the task or issue instructions.

Reserve the event identity before forwarding. Current defaults allow five minutes of clock difference and reject repeats for ten minutes. Acceptance means T3 received a task, not that it succeeded. A crash can reserve an event before forwarding. On a duplicate, lost response or uncertain failure check T3 before resending. No automatic retry for hooks. T3 owns schedules and retains their results.

**Open** (Server §0, §175, §208). Public event intake and social publishing triggers remain future work. [SRV-13](#srv-13--family-reminders) supersedes the earlier assumption that moving the separate legacy bot could wait. Keep existing service uninterrupted and its instructions separate from executable code. Live hook and schedule delivery were not established in these checks.

### SRV-09 · Give agents the right phone and Mac tools

- **Owner** (Mobile §2764–2788, §2609). Any configured agent, including a desktop conversation, may request photos or probe app availability through a reachable paired phone. This replaced Chief-only access, required phrases and agent-supplied run keys. Bind follow-up photo requests to the same phone. Older phones must never mistake a probe for a photo request. Opening a destination still requires the explicit, successful originating phone request. Navigation takes precedence. See [phone services](phone-services.md).
- **Owner** (Mobile §1373) requested tools to inspect and change speaking settings and switch conversations. **Built, rollout unconfirmed** (Server §576–601, §628, §857). The agent tools can read settings without changing them or switch conversations without sending a message. The shared design returns effective settings, accepts only configured agents and counts even an explicit switch to the same agent. A speed change alone never counts as a switch. Current server defaults are 1.5× with 0.5–2× in tenths. Local phone commands do not prove the shared controls are enabled.
- **Owner** (Mobile §2821, §2970–2979, Mac §2671). Make shared voice guidance discoverable across agents. Keep the phone's local time and relevant context with each message. The [updated phone header](voice-modes-and-chat.md#vc5a--what-goes-with-the-message) drops the earlier word budget. Compact recognized older instructions only where the skill exists. Keep host details private. Use one Automation tool name across environments for calendar, reminders and contacts. The server reaches a Mac for Apple services. For reminders try the always-on Mac first. Switch to the notebook only if the first Mac could not have written anything. After an uncertain write, reconcile before doing anything else (Mobile §2227–2764).
- **Current** (Server §145–164, §900–943). Maintain a real synchronized project checkout and shared skills on the server. Preserve local changes. Five-minute updates are an implementation choice. Discovery was verified in several agent runtimes, with Claude unavailable and Grok runtime verification blocked.

### SRV-10 · Preserve data across phone integrations

**Owner** (Mobile §193, §3034). Send Health days directly to the always-on server. Keep private snapshots separate per installation and phone-local date. Validate time zone, coverage, units and sample structure. Replace a day atomically only with a newer export. Never downgrade a complete day or erase known measurements when permissions disappear. Preserve omitted metrics and return the stored revision and completeness on conflict. A day cannot be complete before the next local midnight.

**Verified** (Mobile §3051–3137). Uploads and Mac staging worked. The Mac pulls complete days for a selected installation at login and hourly by default. Staging does not update LifeBase. The old writer remained active. Before changing writers, check coverage and how late corrections reach already logged days. See [phone services](phone-services.md).

**Alerts** (Mobile §188, §2966–3213, Server §965, §1219–1267). Keep device registration separate from permission to send alerts. Reject stale registrations. Update app capabilities even if the push token stays unchanged. Route taps by known agent. An accepted push does not prove the owner saw it. Build 9 registration was verified. The later build 10 installation did not release the pager. **Escalation remained on hold** and the existing wake service remained active. See [urgent alerts](urgent-alerts.md) for the coordinated switch, retries and acknowledgments.

### SRV-13 · Family reminders

**Owner, relayed via Mobile** (25 December 2026). Give the family its own Telegram bot so family requests cannot reach personal conversations, data or tools. Keep the two bot identities, routing and private state separate. Use only family schedule data and the Mac reminders designated for this workflow.

- Send playful reminders only. Never lock a device automatically.
- Record arrival only when someone explicitly reports it. Apply an explicit change for tonight to that night alone. Put lasting rule changes through Panel review and update the spec.

**Verified on 25 December 2026.** The dedicated service runs fixed actions and is enabled at boot. The rules passed verification. Two Telegram polling cycles completed without conflicts. The restricted Mac bridge passed a silent check. No one sent a real reminder or test message during verification.

**Chat disabled.** The isolated T3 instance passed its health check. Keep family chat separate from personal sessions and off until sign-in and chat checks are complete. The latest chat retry and filtering fixes are in source only.

## Operations

### SRV-11 · Keep private data bounded

**Owner** (Server §134, §740, Mobile *relayed* §2421). Keep credentials and writable state private, outside source control and ordinary backups. Avoid message content, requests, credentials and private addresses in operational logs. Remove queued content on acceptance or expiry. Logical deletion does not guarantee physical erasure. Keep receipt references and fingerprints for recovery. Telegram, T3 and providers have independent retention.

**Current** (Server §657–715, §741, §771, §1160–1173). The server’s private diagnostics for phone requests can include submitted speech text, replies, failures, timing and correlation by request and run. Expire them 72 hours from request start, including across restarts. Relay requested photos in memory only. The owner accepts that T3 may retain returned images. The server can confirm dispatch, but phone evidence is needed to explain silence, interruption or playback. The 72-hour rule does not apply to Health archives or conversation history.

**Andrey via Mobile, 31 Dec 2026 · Server live on Skiros at `7d55886`. Phone installation pending.** “kill redaction entirely please” replaces best-effort text filtering. The filter matched `ключ` inside `включаю` and erased about 31,000 characters from the diagnostic copy after a 503. Save the transcript verbatim before dispatch and the reply verbatim when available. The server and [on-device log](phone-services.md#phn-8--diagnose-voice-failures-privately) preserve secrets and URLs within that text. Exclude recordings, images, request headers, playback context and separate credential and URL fields.

### SRV-12 · Run, change and verify safely

**Owner** (Mac §1909–1929, Server §603–610, Mobile §3525–3531). Prefer events and stop unnecessary work. Keep the shared repository current. Test, deploy and verify settled server changes continuously unless a specific hold applies. This authority covers the server only. Publication, deployment, activation and a real device check are separate facts.

**Repository decision** (Server §101–103, §339–344, §956–963). The owner chose one repository and asked to move the Mac app under its own directory too. The server has its own directory and release cycle. The Mac move was tested separately. The published server change preserved the existing Mac and phone layout because the phone still used the shared package at the root.

**Current operational choices** (Server §208, §315–353, §385–391, §945–963, §1219–1267).

- Run one restricted service with exclusive access to its state and one Telegram consumer. Restart on failure. Allow local T3 about a minute to start. Report authentication or compatibility failures promptly without repeating the same warning on every restart. A sleeping remote host must not block local startup.
- Check all configured destinations before switching. Use disposable conversations and synthetic data for delivery tests. A connection check cannot prove voice transcription or Telegram delivery. Verify real routes read-only. Wait for idle use, drain pending work and preserve enrollment, event receipts and Telegram progress. On a Telegram rebind clear obsolete reply mappings and reset to Chief. Do not erase state to force a switch.
- Keep the previous release and matching private settings available together. Check the running release, internal and private-network health, and compatibility with existing clients. Remove temporary enrollments. A held feature can stay out of a separate release, as it did when live history shipped before escalation.

**Implementation references** · [Server operations](../../server/README.md) · [Private hooks](../../server/internal/hooks/README.md) · [Phone contract](../mobile-server-contract.md). Some older examples describe queued phone messages or a shorter endpoint list. SRV-06 and SRV-07 reflect the later behavior.
