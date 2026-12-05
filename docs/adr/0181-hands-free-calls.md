# 0181. Hands-free calls

Area: chat-composer

## Keep one audio session open for the whole call

A hands-free call, shown in the composer as a "Call" button with a phone icon that reads "End" during the call, the labels of the Phone app, is a voice conversation that runs like a phone call. One `.playAndRecord` session with voice processing (echo cancellation, noise suppression, automatic gain) stays active from the tap that starts the call until it ends, so the `audio` background mode keeps the app running with the screen locked. The microphone tap never stops between turns, because iOS will not start a recording from the background; `HandsFreeCapture` only ignores input while Hermes thinks. Replies play through the same `AVAudioEngine`, not a separate player, so voice processing knows what the speaker is saying and cancels it from the microphone.

Lives in: `HermesMobile/Features/Chat/ComposerVoiceInputController.swift` (`HandsFreeVoice`)

## Offer calls only in Hermes gateway chats

The call button appears only for Hermes gateway sessions. The legacy webui send path sends and consumes staged attachments, so a spoken turn there would carry a staged file the user did not mean to send. A call, a pending microphone permission request for a call, dictation and voice-note recording each hold the microphone, and the others cannot start while one does. When permission is granted, the call starts only if the same chat is still open, Hermex is unlocked and the app is in the foreground.

## Detect speech by level, confirm it with the sound classifier

`HandsFreeSilenceDetector` starts a take when input stays above −40 dB for 0.1 s and ends it after 1.4 s below that level. A take is capped at 30 s, so steady noise above the threshold cannot hold it open. Silence never ends the call; only the user's tap on End does, the same as hanging up a phone call, so a call can sit open while the user thinks or steps away.

While a reply plays, the bar is −30 dB held for 0.35 s, so echo that cancellation misses does not cut the reply off. When playback ends, `endBargeIn` returns the detector to the normal thresholds even if loud sound was heard during playback.

`HandsFreeVoiceClassifier` runs Apple's on-device sound classifier on a private queue and records when it last heard a voice label (speech, whispering, shout or yell) at 0.5 confidence or more. A take, or a barge-in, counts only when a voice was heard from 1.5 s before its onset, since the classifier answers about a second late. Coughs, chimes and doors are dropped and listening continues. If the classifier cannot start, every loud sound counts as a voice. The classifier cannot tell the user from VoiceOver or from leaked reply audio.

Lives in: `HermesMobile/Features/Chat/ComposerVoiceInputController.swift` (`HandsFreeCapture`, `HandsFreeSilenceDetector`, `HandsFreeVoiceClassifier`)

## Stream reply speech sentence by sentence

When the gateway has `/api/audio/speak-stream`, the call opens one socket per reply while the message is being sent, forwards reply text as the model writes it (`HandsFreeReplyFeed` holds text that arrives before the socket opens), and plays the 16-bit mono PCM the gateway returns for each finished sentence. A WebSocket frame may end in the middle of a sample, so `HandsFreePCM` carries an odd byte into the next frame. Talking over the reply sends `stop`. If the socket does not open or produces no audio, the call reads the finished reply through the Listen speech path instead. On the gateway Webapp, the stream's ticket opens that socket and nothing else. The standalone dashboard and `serve` surfaces have no scoped socket ticket, so there the call uses their general WebSocket ticket, which the speech socket accepts.

A final answer that arrives in one piece at turn completion (`hermesTurnDidComplete`), not as deltas, is forwarded to the socket too; otherwise interim narration such as "Let me check" would be spoken and the answer skipped.

If the socket fails, the gateway sends `end` before the app has sent `done`, or it sends `end` with `failed: true` (sentence synthesis failed after some audio), the call plays what arrived, waits for the reply to finish, and reads the rest through the Listen speech path. Gateways without the `failed` flag end a failed stream with a plain `end`, so the call also treats the stream as cut short when a WAV piece ended before its declared length, or when the text sent is more than 20 characters per second of audio received. Kokoro speaks 12 to 16 characters per second, so a complete reply stays under that bound. The model can write several sentences while the first is still being synthesized, so the text forwarded when audio arrived overstates what was spoken. `HandsFreeReplyFeed.heardEstimate` caps it at 10 characters per second of audio received. Kokoro speaks faster than that, so the estimate errs toward replaying too much. The rest starts after the last sentence end before that point. The gateway sends no sentence markers, so this can repeat a sentence but should not skip one. Talking during the wait interrupts it as usual.

## Speaking while Hermes works aborts the turn

While a turn runs and no reply is playing, for example during a long tool call, the call keeps listening in a third detector mode, `HandsFreeListening.whileWorking`. It uses the normal speech level, since nothing is playing to echo. Once the sound classifier confirms a voice, the call stops the turn right away, as the Stop button would, and records the rest of what the user says as the next message, sent with `interrupted`. It does not wait for the transcript or look for particular words, because the user wants talking to take the turn the way it does in a conversation. The cost is that another voice in the room, or a transcript that comes back empty, can stop a turn the user wanted. A steer, which Hermes reads only after the running tool finishes, would not stop a slow tool such as a cold Messages send.

## Play a quiet working tone during long turns

Without a screen to look at, a long tool call sounds the same as a dead call. While a turn runs and nothing is playing, the call plays `HandsFreeCue.working`, a single 90 ms note that fades out quickly and carries far less energy than the failure tone (about 25 dB softer), so it stays in the background. A louder 140 ms version was tried and was too prominent once playback worked. It sounds when a tool starts, counted from the `tool.start` events the chat already receives, and every 5 seconds after the last tone while the turn is still working. Tool starts less than 3 seconds after a tone are skipped so a burst of tool calls does not stutter, and an answer that starts speaking within 5 seconds without a tool gets no tone. Reasoning gives no signal because the gateway sends reasoning only when `display.show_reasoning` is on. The tone plays on the reply player, like the failure tone, because a separate player node was never stopped and restarted, so after an audio engine restart it could report playing while staying silent; nothing else uses that player while a turn is working, and reply playback reconnects it for its own format. The tone stops when reply speech starts or the user aborts the turn. If Hermes speaks a short lead-in such as "Let me look that up" and then calls tools, the reply audio runs out while the turn is still working; the same rules then apply again, counted from when the audio ran out, and a tool that started while the lead-in was still playing counts as starting when it ran out, so the first tap plays as soon as the lead-in ends, and the reply player is reconnected for the reply's format when more speech arrives. Voice processing removes the call's own output from the microphone, and the classifier must hear a voice before the turn is aborted, so the tone should not abort the turn it reports on.

## Say when Hermes is compacting

Compacting a long conversation with the local model takes a minute or more, and on a call that wait would otherwise sound like the working tap and nothing else. The chat already learns that compaction started from the gateway's `status.update` of kind `compacting`, so the call reads the same flag: the first time it sees it while Hermes is working, or while a reply waits for more audio, it says "Please wait, I'm compacting the conversation" once in the reply voice, then the taps carry on every 5 seconds. The notice is synthesized on first use and kept for the rest of the call. It is announced again only after compaction has ended and starts again. While the notice plays during work, the call listens with the louder over-reply bar instead of the working one, so the notice leaking into the microphone does not stop the turn; speech over it still stops the turn as usual.

Speaking while Hermes is compacting does not stop the turn. Stopping it throws the unfinished summary away, so the next turn pays the same wait again, and the task the user was waiting on is lost; a question like "are you still compacting?" is not meant to cancel anything. The call records and transcribes what was said and keeps listening for more. As soon as the gateway reports that compaction ended, it stops the turn and sends everything it held as one message, the same as speaking over a turn that is not compacting. A dropped connection also clears the compacting flag, but it says nothing about the host, so the call does not stop the turn on it: the held speech waits for the turn to finish and is sent once the chat is connected again. While a take is being held, playback does not re-arm the microphone, because re-arming would discard the take, and the take's end chirp is skipped while a reply is playing, because cues share the reply's player. Waiting for the whole turn instead would make Hermes ignore "stop" for the rest of a long task, with more compactions likely along the way. If the turn finishes first, the held speech is sent after its reply has been read. A transcript that matches the compaction notice itself is dropped as echo. To cancel a slow compaction, end the call or tap Stop.

## Drop a barge-in that is the reply's own echo

Voice processing removes most of the reply from the microphone, but on a loud speaker it sometimes leaves enough that the louder over-reply bar and the voice classifier both pass; on 2026-12-05 the reply "You're right to call that out" stopped itself and was sent back as the message "right to call that out." Raising the bar would depend on volume and phone, so the call compares words instead. When a barge-in stops a reply, it records the reply text and how much of it had played, estimated at 10 characters a second of played audio. If the transcript has at least three words and at least 60% of its word pairs appear in the reply around that point (from 150 characters before the estimate to twice the estimate plus 150), the call drops the transcript, sends nothing and does not stop the turn, waits for the reply to finish, and reads it again from the start of the sentence that was playing. Transcripts of one or two words always count as the user, so a real "stop" or "wait" is never dropped; a short echo still gets through.

## Mark when the call hears you start and stop

The call plays `HandsFreeCue.voiceStart`, a soft rising pair of 50 ms notes, once per take when the voice classifier confirms that the take is a voice, and `HandsFreeCue.voiceEnd`, the same pair falling, when it decides the take has ended and sends it to transcription. The take itself starts recording on loudness alone (0.1 s above −40 dB), but a loud noise must not chirp, so the start cue waits for the classifier and can lag the first word by up to about a second; the classifier already runs at its shortest window with 0.75 overlap. Over a reply or while Hermes works, the same confirmation stops the reply or the turn, and the cue plays after it. If the classifier cannot start, every loud take counts as a voice and the cue follows loudness. The end cue comes 1.4 seconds after the last loud frame, the same pause that ends the take. Both play on the reply player like the other cues, and voice processing removes them from the microphone, so the start cue does not end up in the recording that is transcribed.

## Read WAV inside the speech stream

The gateway asks the TTS server for raw PCM, but audio.cpp answers with a WAV file for each sentence, and gateways that do not unwrap it forward the file as is. `HandsFreeWAVReader` handles this in the app so the call works against an unmodified gateway. If the first frame starts with a RIFF/WAVE header, it treats each sentence as a WAV piece: it joins a header split across frames, takes the sample rate from the `fmt ` chunk, plays only the bytes of the `data` chunk, and drops anything after it. A piece that is not mono 16-bit PCM, has a rate of 0, changes rate mid-reply, or starts before the previous one finished ends the stream as cut short. If the first frame is not WAV, every frame is played as raw PCM, as from a gateway that already unwraps it.

Before playing anything, the call checks that the engine is running. A phone call or Siri stops the engine, and `AVAudioPlayerNode.play()` on a stopped engine raises an exception. An audio-session interruption therefore abandons the current reply's playback, and the call picks up again when iOS ends the interruption.

## Signal failures with a tone

The user may not be looking at the screen, so a silent failure sounds the same as a slow reply. When a take fails to transcribe, a spoken message is not sent, a sent message produces no new reply, or the reply's speech cannot be synthesized or decoded, the call plays `HandsFreeFailureCue`, a short falling two-note tone, through its own player and then listens again. The tone is generated in code rather than played as a system sound, so it follows the call's audio route and voice processing. An empty transcript gets no tone, since that is usually a cough or background noise.

Lives in: `HermesMobile/Features/Chat/ComposerVoiceInputController.swift`, `HermesMobile/Networking/Hermes/HermesGateway.swift` (`HermesSpeakStream`), `HermesMobile/Networking/Hermes/HermesConnection.swift`

## Send a spoken turn on its own path

A take does not go through the composer draft. `ChatViewModel.sendSpoken` submits the transcript directly, without staged attachments or quotes, and without slash-command parsing, so a typed draft survives a call. If a reply is still running when the user speaks, the call first stops it and waits for it to end (`stopReplyForHandsFree`). Only then does it attach the next reply feed and submit. If the old reply is still running after the stop, `sendSpoken` does not queue the take behind it; it reports the take as not sent. Otherwise the rest of the interrupted reply would be read as the new answer, and steer or interrupt sends would drop the spoken-turn fields, which only `prompt.submit` carries. `sendSpoken` reports whether the message went out; if it did not, the call reads nothing and listens again, rather than re-reading the previous reply.

The finished-reply fallback identifies a reply by message ID (`HandsFreeVoice.Reply`), not text, so a second identical reply such as "Yes." is still read, and an old reply is not read again when no new one arrives.

The model's copy of the text (`api_text`) carries a short spoken-reply note, while the transcript keeps the words said, and `interrupted` tells the model its last reply was cut off. The app sends neither `voice_turn` nor its routing: that route lowers reasoning to `auxiliary.voice_chat`'s level, and a call keeps the chat's own model and reasoning. The fields go only to Hermes 0.22.1 or newer, the first release whose canonical `prompt.submit` accepts them, and not with images.

Lives in: `HermesMobile/Features/Chat/ChatViewModel.swift`, `HermesMobile/Features/Chat/ChatView.swift`, `HermesMobile/Features/Chat/HermesChatTurnCoordinator.swift`, `HermesMobile/Networking/Hermes/HermesCall.swift`, `HermesMobile/Networking/Hermes/HermesCompatibility.swift`

## Answer clarify questions in a call by asking aloud

The user cannot see or answer a `clarify` card during a call, and an unanswered card stalls the turn until it times out. Questions for the call's chat are answered at once with a request to ask the question in the spoken reply instead. The spoken-turn note asks the model not to use `clarify` in the first place. Questions restored after a reconnect get the same answer, and a question delivered twice is answered once without showing a card. Typed chats and other chats still show the card, a failed auto-answer shows it and is tried again when the question is delivered again, a batch with nothing left to answer shows the card, and approvals are unchanged. Removing the tool for one turn is not possible, and changing the tool list mid-chat would break the prompt cache.

Lives in: `HermesMobile/Features/Chat/HermesChatRequests.swift`, `HermesMobile/Features/Chat/HermesChatTurnCoordinator.swift`

## Own the microphone for the whole call

Dictation and voice notes are disabled while a call is on, and the call button is disabled while a voice note records. Both recorders set the shared `AVAudioSession` category and deactivate it when they finish, and clear `ComposerAudioCaptureState`, after which Listen and inline audio would switch the session to playback and turn the call's microphone off.

When Hermex's app lock engages, the call ends. The lock window covers the chat without making it disappear, so the call would otherwise keep recording, sending and speaking behind the lock. The app lock engages only when the app returns to the foreground after the relock delay, so a call with the iPhone itself locked keeps running until then.

Lives in: `HermesMobile/Features/Chat/ChatComposerView.swift`

## Quiet the call's session with the relay's presence lease

The call's conversation stays quiet for the whole call, on screen or not. The app sends the relay's existing presence lease for the call's server and session and renews it every minute. The relay caps a lease at two minutes from receipt, so a crash ends it soon. With `nil`, the app ends the lease, re-registering the leased server's device (and the previously leased one, so its lease ends at once). Every registration replaces the last, so registrations for the leased install carry the lease, and a preference save mid-call keeps it. Lease fields are never stored with the pairing. The relay honors the lease only when the pairing's `presence_suppression` (Quiet the Open Chat) is on. A new chat has no session until its first message, so the call reports the session again after each send, and only after checking that the call was not ended during the send.

Local completion alerts skip the call's session; failure alerts still fire. Approvals and failed turns still alert.

Lives in: `HermesMobile/Push/PushNotificationRouter.swift` (`PushPresence`), `HermesMobile/Push/PushRegistrar.swift`, `HermesMobile/Push/PushRelayClient.swift`, `HermesMobile/Config/AppTheme.swift`
