# Bridge protocol

The app starts the helper with a single argument, a private data directory (absolute path). JSON lines on stdin (requests) and stdout (events), EOF quits. Missing fields are zero values. Timestamps default to Unix seconds (integer), all IDs are strings, chat and sender are normalized JIDs. Use arrays even for single messages. Emit only JSON on stdout.

## Events by type

- {"type":"connection","state":"connecting|qr|online|offline|loggedOut","text":"qr payload or details","self":"own jid"}
- {"type":"contacts","contacts":[{"id":"jid","name":"display name","group":true,"members":["jid"]}]} for names, roster updates. Omit members if unknown. Group id ends @g.us.
- {"type":"messages","history":true,"messages":[Message]} use history for sync batches, false for live updates
- {"type":"timers","history":true,"timers":{"jid":86400}} replaces all active disappearing message timers at startup. Subsequent events omit `history` and update only the listed chats. Zero disables a timer.
- {"type":"receipt","chat":"jid","ids":["id"],"state":"delivered|read"}
- {"type":"settings","settings":[{"chat":"jid","archived":false,"pinned":true,"mutedUntil":-1,"markedUnread":false}]} updates only the listed fields. A mute ends at the given timestamp, 0 clears it and -1 mutes indefinitely.
- {"type":"autoUnarchive","active":true} moves archived chats back to Chats on new incoming messages.
- {"type":"markRead","chat":"jid","active":true,"time":123} clears unread counts through this timestamp without sending receipts. False marks the chat unread.
- {"type":"star","chat":"jid","id":"msg id","active":true} updates the star on one message. History messages may include `starred:true`.
- {"type":"typing","chat":"jid","sender":"jid","active":true}
- {"type":"call","id":"call id","sender":"jid","chat":"jid","video":false,"time":123,"state":"offer|terminate|accept|reject"}
- {"type":"media","chat":"jid","id":"msg id","path":"absolute local file"}
- {"type":"error","text":"human readable error","request":"request id if applicable"}
- {"type":"ack","request":"request id","id":"sent id","chat":"jid"} on successful send, react, edit, delete, forward or createGroup. ALSO emit messages for successful sends, forwards, edits, deletes, reactions. Emit contacts for created groups.

Message example with optional fields included
{"id":"msg id","chat":"jid or status@broadcast","sender":"jid","name":"sender push name","mine":false,"time":123,"kind":"text|image|video|audio|voice|document|sticker|contact|location|poll|vote|reaction|edit|delete|unsupported","text":"body, caption, reaction emoji (empty to remove), edited text or fallback description","target":"original id for reaction/edit/delete","quote":"quoted id","quoteText":"preview","quoteName":"author","forwarded":false,"mentions":["jid"],"filename":"filename","path":"local media if available","ref":"opaque reference for future commands, persisted in local db","expires":123}

## Requests by type

- {"type":"send","request":"uuid","chat":"jid","text":"text or caption","path":"optional absolute file","kind":"text|image|video|audio|voice|document","mentions":["jid"],"message":Message} optional message is quoted original
- {"type":"react|edit|delete|forward|download","request":"uuid","chat":"jid","message":Message,"text":"emoji, empty to remove, or edited text"} chat is destination for forwarding. For download emit media event.
- {"type":"createGroup","request":"uuid","text":"subject","members":["jid"]}
- {"type":"timer","request":"uuid","chat":"jid","timer":86400} sets the duration in seconds for new messages in a chat. Allowed values are 0, 86400, 604800 and 7776000. Success emits an ack.
- {"type":"poll","request":"uuid","chat":"jid","text":"Question","options":["A","B"],"active":true} creates a text poll with 2–12 options. Set `active` to allow multiple answers.
- {"type":"vote","request":"uuid","chat":"jid","message":Message,"options":["A"]} replaces your selections on the original poll. An empty array withdraws your vote.
- {"type":"members","chat":"jid"} emit contacts with group members
- {"type":"read","chat":"jid","sender":"jid","ids":["msg id"]}
- {"type":"archive|pin|mute|markRead","request":"uuid","chat":"jid","active":true,"time":123} syncs a chat setting. Use the latest message timestamp for archive and markRead, the end time for mute and omit it for pin.
- {"type":"star","request":"uuid","chat":"jid","message":Message,"active":true} stars a message. False removes its star.
- {"type":"typing","chat":"jid","active":true}
- {"type":"logout|reconnect"}

## Additional fields and operations

- `forwardingScore` tracks prior forwards. A `card` may include a visible web link, map position or contact phone number. The app does not fetch link previews.
- A `poll` message carries `poll.options`, `poll.limit` (0 allows all), the original `wireChat` and `wireSender` and any synced `votes` by voter. A `vote` message targets the poll ID. Each ballot contains `choices` as base64 SHA-256 option hashes and a `timestamp` in milliseconds to order changes. The device helper handles poll encryption.

- A message always has `sender`, `name`, `mine`, `time`, `kind`, `text`, `id` and `chat`. The bridge marks unread history items with `unread:true`. Optional `mentionAliases` maps mention IDs to contact IDs for display. Keep the original text for forwarding.
- The contact field `group` is required. `community` identifies the parent community for a linked group and equals the group ID on a parent. Group snapshots include `members` and `admins`. When only the title changes, retain the previous roster. An empty roster signals departure.
- `groupAction` takes `chat`, `request` and `kind`. Use `rename` with `text`, `leave` with no argument, or `add`, `remove`, `promote` or `demote` with one ID in `members`. Success emits an ack and a roster refresh.
- `avatar` requests take a chat ID. The corresponding event includes the ID and an absolute thumbnail path or an empty string.
- `presence` takes `active` and controls whether the client announces availability. Chat typing uses a separate command.
- Call events can include `mine`, `history`, or the state `missed`. To decline a current direct offer, send `rejectCall` with the original call ID and sender. Call media stays in WhatsApp for Mac.
- Voice messages use `kind:voice` with an Ogg Opus file, `seconds` and an optional base64 `waveform`. Other audio files use `audio`.
- Incoming media may include a base64 `thumbnail` (up to 24 KiB). Download responses include `request`. Automatic downloads use `kind:preview` and accept only non-expiring photos and stickers up to 512 KiB.
- Never log the JSON stream. QR codes, media references, addresses and message bodies are private.
