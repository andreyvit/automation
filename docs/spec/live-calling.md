# Live calling

**Draft spec · Research snapshot from 2 January 2027. Not implemented or approved for build.**

[Automation overview](README.md) · [Server and delivery](server.md) · [Phone services](phone-services.md) · [Urgent alerts](urgent-alerts.md)

**Relayed request · Andrey via Chief of Staff · 2 Jan 2027, 16:55 Tbilisi.** Before deciding whether to build, record the research and initial safety and product design for outbound calls that Automation and T3 agents could conduct on their own. Include calls to Tbilisi (`+995`) in Georgian, Russian, English and Turkish. In Automation Mobile, let the owner follow an optional live transcript, answer questions during the call or use **Take over** for a warm transfer.

## CALL-1 · Why Automation needs its own calling path

**Relayed request.** An agent needs to call a Georgian number from a T3 conversation. Grok Bot gave this reply on 2 January 2027.

> "No, unfortunately I can't. I can only call numbers in the US, Canada, the UK and Australia, and calls are only available to users in those countries too, so I can't dial Georgian +995 numbers right now."

**Research snapshot · 2 Jan 2027.** According to the [Grok Bot documentation](https://docs.grok.com/grok-bot/chat-and-collaboration) and [FAQ](https://docs.grok.com/grok-bot/faq), Grok Bot restricts both the caller and the destination to the US, Canada, the UK and Australia. A person must tap **Call** in the Grok Bot app. No public `placeCall` API exists. The documented channels include the app, X Chat, Slack, Teams, iMessage and email. Telegram is absent. Grok Bot requires disclosure of AI use and recording. Grok Voice lists 20 native languages including English, Russian and Turkish. Georgian (`ka`) is missing.

**Grok Bot controls to borrow.** Review and approve the brief before dialing. Follow the live transcript, tap **End call** or use **Take over** to reach the owner’s phone. If the other person asks for a detail missing from the brief, show an **ask-owner question card** with a timeout. After the call, offer transcript and recording export.

## CALL-2 · Require approval, disclose AI and keep secrets off the line

**Proposed guardrails · unapproved.**

- **Before dialing**, require the owner to confirm the callee, number, goal, language and constraints for each call. Never place unattended cold calls.
- **At the start**, tell the person who answers that an AI assistant is calling. Say whether Automation records audio and whether it transcribes the call. Do not assume a US one-party consent rule applies in Georgia.
- **For sensitive verification**, use **Take over** to transfer the call to the owner’s phone before verification begins. Never put bank PINs, card CVVs, one-time passwords (OTPs), SIM PUKs such as a Magti PUK, or account passwords in a brief. Never connect SMS or OTP readers to the calling agent.

## CALL-3 · Split control across T3, Skiros and Automation Mobile

**Agent proposal · unapproved.**

- **T3.** Any thread, including Chief, Shopping or Medical Advisor, can use an MCP tool to propose a call. Send the callee, number, goal, language and constraints. Wait for explicit approval before dialing.
- **Automation Mobile (iOS).** Show the brief with **Approve** and **Cancel**. During the call, offer the live transcript, **End call** and **Take over**. For a missing detail, ask “They asked X. How should I answer?” Give the owner a limited time to reply. For a warm transfer, connect the owner by phone before the agent leaves.
- **Automation Server (Skiros).** Bridge the SIP trunk, LiveKit and the voice model. Track call state and store transcripts and recordings under the rules still open in CALL-7.
- **Language routing.** For `ru`, `en`, `tr` and the other Grok Voice languages, use `grok-voice-3.0` over SIP to keep keypad, hangup and transfer controls. For `ka`, start with an Azure `ka-GE` speech recognition, reasoning and speech synthesis pipeline. Compare ElevenLabs `eleven_v3_conversational` and Gemini Live `ka` before choosing.

## CALL-4 · Voice and live-thinking models

**Research snapshot · 2 Jan 2027.**

### English, Russian, Turkish and 17 other native languages

[xAI Grok Voice 3.0](https://docs.grok.com/developers/models/speech-to-speech) (`grok-voice-3.0`, alias `grok-voice-latest`) uses the same native [speech-to-speech](https://docs.grok.com/developers/model-capabilities/audio/speech-to-speech) model family as Grok Bot calls. It handles both sides of the audio exchange without separate speech recognition, language and speech synthesis models.

- **Live thinking.** During the call, `reasoning.effort` accepts `"high"` (default) or `"none"`. The person who answers hears only the spoken response. The model keeps its reasoning private.
- **Tools.** The [voice agent](https://docs.grok.com/developers/model-capabilities/audio/voice-agent) can use server-side `web_search`, `x_search`, `file_search` and `mcp` during a call. Custom functions could ask the owner or look up a detail in LifeBase.
- **Cost and duration.** Audio costs $0.08/min plus $0.004 per billed text `conversation.item.create`. A session lasts at most 120 minutes.
- **Languages.** `language_hint` accepts only the 20 codes in the [language table](https://docs.grok.com/developers/model-capabilities/audio/text-to-speech). Accuracy varies for unlisted languages. There is no `ka` hint.

**The carrier must dial.** The [xAI SIP endpoint](https://docs.grok.com/developers/model-capabilities/audio/speech-to-speech/sip) at `sip:{number}@sip.voice.x.ai` accepts inbound calls only. Our carrier or SIP server dials the destination and bridges the answered call into [xAI SIP](https://docs.grok.com/developers/model-capabilities/audio/sip).

**Only SIP supports xAI’s phone controls.** Use `send_dtmf` to press keys in an automated phone menu (IVR), receive keypad events, hang up with `POST .../hangup` or transfer with `POST .../refer`. A plain audio WebSocket bridge to `wss://api.grok.com/v1/realtime` lacks these [native controls](https://docs.grok.com/developers/rest-api-reference/inference/voice).

### Georgian

**First use.** A structured, one-minute call to a Tbilisi shop, clinic or farm looks feasible after disclosure and a check on real 8 kHz Magti and Silknet mobile audio. Ask about stock, hours, delivery or an appointment. Expect trouble first with fast local dialect, street addresses and proper names. Open-ended medical or legal calls carry more risk.

**Best candidate for natural Georgian.** Use separate speech recognition (STT), a reasoning model with tools and speech synthesis (TTS). Azure offers the only first-party native Georgian neural voice pair the research found. Start there for a local sound.

| Step | Options for Georgian |
| --- | --- |
| Recognize speech | [Azure Speech](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/language-support) supports real-time, streaming, fast and LLM speech for `ka-GE`. [ElevenLabs Scribe v2 Realtime](https://elevenlabs.io/docs/overview/capabilities/speech-to-text) lists `kat` with a published word error rate above 5% and at most 10%. [Google Chirp 2 and 3](https://cloud.google.com/speech-to-text/v2/docs/speech-to-text-supported-languages) list `ka-GE`. [Deepgram](https://developers.deepgram.com/docs/models-languages-overview) lists monolingual `nova-3` for `ka`. Flux lacks Georgian. |
| Decide what to say | Any reasoning model with tools, such as Neon, Sol, Grok or Claude. |
| Speak | Azure Neural offers `ka-GE-EkaNeural` (female) and `ka-GE-GiorgiNeural` (male). [Google Cloud Gemini-TTS](https://cloud.google.com/text-to-speech/docs/gemini-tts) lists `ka-GE` in Preview. |

**Fastest test with an existing account.** The connected ElevenLabs MCP exposes `make_outbound_call`. On 2 January the paid Creator account had zero agents and zero phone numbers configured. [ElevenLabs](https://elevenlabs.io/docs/overview/models) lists `ka` for `eleven_v4`, `eleven_v4_turbo`, `eleven_v3` and `eleven_v3_conversational`. Multilingual v2 and Flash v2.5 lack Georgian. Most premade voices target several languages. The shared library includes the Georgian voice Luka Iveri. Ask a friend how it sounds on a mobile before calling Tbilisi shops.

**Native speech-to-speech.** [Gemini Live](https://aistudio.google.com/docs/live-api/capabilities) (`gemini-3.8-live` and `gemini-4-live`) was the only major native speech-to-speech option reviewed that [listed Georgian](https://docs.cloud.google.com/gemini/platform/models/live-api/configure-language-voice). Quality over an 8 kHz phone line (PSTN) remains unverified. Include it in the three calls in CALL-7.

**Avoid for Georgian.** Skip Grok Voice, [OpenAI Realtime](https://platform.openai.com/docs/guides/realtime) (`gpt-realtime` and `gpt-live` SIP, opened 2 Nov 2026, no `ka`), Deepgram Flux, Speechmatics and Whisper.

## CALL-5 · Open-source voice and telephony frameworks

**Research snapshot · 2 Jan 2027.** The counts and activity below reflect that date.

| Framework | Fit for these calls |
| --- | --- |
| [LiveKit Agents](https://github.com/livekit/agents) · Apache-2.0 · 16.2k★ · active | Default candidate for a `+995` trunk. Native inbound and [outbound SIP](https://docs.livekit.io/telephony/making-calls/outbound-calls/) (`CreateSIPParticipant`), cold transfer via `REFER`, warm transfer and native MCP tools. One Georgian trunk could serve Grok Voice for `ru`/`en`/`tr` and Azure, ElevenLabs or Gemini Live for `ka`. |
| [Pipecat](https://github.com/pipecat-ai/pipecat) · BSD-2-Clause · 18.4k★ · active | Strong pipeline with Twilio, Telnyx and Plivo WebSocket serializers. LiveKit fits a direct local SIP trunk better. |
| [Bolna](https://github.com/bolna-ai/bolna) and [Bolna MCP](https://github.com/bolna-ai/mcp) · MIT · 873★ · active | Closest thin MCP wrapper. Exposes `start_outbound_call`. We still need to connect SIP, STT and TTS. |
| [TEN Framework](https://github.com/TEN-framework/ten-framework) · 11.3k★ | Apache-2.0 with extra Agora license restrictions. |

**Skip** [vocodedev/vocode-core](https://github.com/vocodedev/vocode-core) (last push in November 2024) and `ZeframLou/call-me` (calls only the owner).

## CALL-6 · Georgia (+995) SIP trunks, local caller ID and pricing

**Research snapshot · 2 Jan 2027.** Georgian operators require caller ID (CLI) assigned under the trunk contract. A caller cannot spoof a US Twilio number. Tbilisi shops and clinics often ignore foreign or unknown numbers, and carriers may flag them as spam. Call from a **Tbilisi `+995 32` number**.

| Carrier | Outbound per minute | Local number (DID) and terms |
| --- | --- | --- |
| [MyPhone.ge](https://www.myphone.ge/tarrifs/) · first choice for Tbilisi | 0.04 GEL to a Tbilisi landline, 0.15 GEL to a Georgian mobile | 1 GEL/month plus 20–500 GEL once for a Tbilisi geographic number. Standard SIP `REGISTER`. Requires Georgian ID or a Georgian entity. |
| [Zadarma](https://zadarma.com/en/tariffs/numbers/georgia/) · easiest fallback without a Georgian entity | About $0.20 landline, $0.22–$0.27 mobile | Tbilisi `032` costs $15/month or $10/month on an annual plan. Requires a passport and a Tbilisi address. |
| [Telnyx](https://telnyx.com/phone-numbers/georgia-country) · fine for US/EU, expensive for daily `+995` calls | [$0.26–$0.47](https://telnyx.com/pricing/voice-api) | Georgian numbers start at $15/month. |
| [Twilio](https://www.twilio.com/en-us/voice/pricing/ge) · avoid for `+995`, fine for US/UK/EU | $0.37–$0.47 | No Georgian numbers. The recipient sees foreign caller ID. |

**One minute in Russian** to a Georgian mobile costs about **$0.14** for MyPhone.ge (0.15 GEL) and Grok Voice audio ($0.08), before fixed fees and billed text items.

## CALL-7 · Open decisions and pre-build checks

**Open before build.**

- **Carrier.** Compare onboarding with MyPhone.ge and Zadarma. From Skiros, verify SIP `REGISTER` and `INVITE` and check the caller ID on the receiving phone.
- **Georgian.** Make three disclosed calls to a friend over the same SIP trunk on real 8 kHz Magti/Silknet mobile audio. Compare Azure `ka-GE` STT with EkaNeural or GiorgiNeural, ElevenLabs `eleven_v3_conversational` with Luka Iveri, and Gemini Live `ka`. Check what each understands and how natural it sounds.
- **Phone controls.** Bridge an answered call to `sip:{number}@sip.voice.x.ai`. Verify that `send_dtmf` reaches the IVR. Compare `POST .../refer` with a LiveKit warm transfer. Confirm the owner can speak to the other person before the agent leaves.
- **Disclosure and timeouts.** Agree on exact opening words in `ka`, `ru` and `en`. Decide when approval and ask-owner cards expire and what the agent does if the owner misses a question.
- **Records.** Decide when to record or transcribe, where to store each result, how long to keep it and what to file in LifeBase.
