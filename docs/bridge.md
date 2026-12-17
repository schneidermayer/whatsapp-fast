# Bridge protocol

The app starts the helper with a single argument, a private data directory (absolute path). JSON lines on stdin (requests) and stdout (events), EOF quits. Missing fields are zero values. All timestamps are Unix seconds (integer), all IDs are strings, chat and sender are normalized JIDs. Use arrays even for single messages. Emit only JSON on stdout.

## Events by type

- {"type":"connection","state":"connecting|qr|online|offline|loggedOut","text":"qr payload or details","self":"own jid"}
- {"type":"contacts","contacts":[{"id":"jid","name":"display name","group":true,"members":["jid"]}]} for names, roster updates. Omit members if unknown. Group id ends @g.us.
- {"type":"messages","history":true,"messages":[Message]} use history for sync batches, false for live updates
- {"type":"receipt","chat":"jid","ids":["id"],"state":"delivered|read"}
- {"type":"typing","chat":"jid","sender":"jid","active":true}
- {"type":"call","id":"call id","sender":"jid","chat":"jid","video":false,"time":123,"state":"offer|terminate|accept|reject"}
- {"type":"media","chat":"jid","id":"msg id","path":"absolute local file"}
- {"type":"error","text":"human readable error","request":"request id if applicable"}
- {"type":"ack","request":"request id","id":"sent id","chat":"jid"} on successful send, react, edit, delete, forward or createGroup. ALSO emit messages for successful sends, forwards, edits, deletes, reactions. Emit contacts for created groups.

Message example with optional fields included
{"id":"msg id","chat":"jid or status@broadcast","sender":"jid","name":"sender push name","mine":false,"time":123,"kind":"text|image|video|audio|document|sticker|reaction|edit|delete|unsupported","text":"body, caption, reaction emoji (empty to remove), edited text or fallback description","target":"original id for reaction/edit/delete","quote":"quoted id","quoteText":"preview","quoteName":"author","forwarded":false,"mentions":["jid"],"filename":"filename","path":"local media if available","ref":"opaque reference for future commands, persisted in local db","expires":123}

## Requests by type

- {"type":"send","request":"uuid","chat":"jid","text":"text or caption","path":"optional absolute file","kind":"text|image|video|audio|document","mentions":["jid"],"message":Message} optional message is quoted original
- {"type":"react|edit|delete|forward|download","request":"uuid","chat":"jid","message":Message,"text":"emoji, empty to remove, or edited text"} chat is destination for forwarding. For download emit media event.
- {"type":"createGroup","request":"uuid","text":"subject","members":["jid"]}
- {"type":"members","chat":"jid"} emit contacts with group members
- {"type":"read","chat":"jid","sender":"jid","ids":["msg id"]}
- {"type":"typing","chat":"jid","active":true}
- {"type":"logout|reconnect"}

## Additional fields and operations

- A message always has `sender`, `name`, `mine`, `time`, `kind`, `text`, `id` and `chat`. The bridge marks unread history items with `unread:true`. Optional `mentionAliases` maps mention IDs to contact IDs for display. Keep the original text for forwarding.
- The contact field `group` is required. Group snapshots include `members` and `admins`. When only the title changes, retain the previous roster. An empty roster signals departure.
- `groupAction` takes `chat`, `request` and `kind`. Use `rename` with `text`, `leave` with no argument, or `add`, `remove`, `promote` or `demote` with one ID in `members`. Success emits an ack and a roster refresh.
- `avatar` requests take a chat ID. The corresponding event includes the ID and an absolute thumbnail path or an empty string.
- `presence` takes `active` and controls whether the client announces availability. Chat typing uses a separate command.
- Call events can include `mine`, `history`, or the state `missed`. To decline a current direct offer, send `rejectCall` with the original call ID and sender. Call media stays in WhatsApp for Mac.
- The helper accepts `voice` for pre-encoded Ogg Opus. The app records AAC and sends it as `audio`. Download responses also include `request`.
- Never log the JSON stream. QR codes, media references, addresses and message bodies are private.
