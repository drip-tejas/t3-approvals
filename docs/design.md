# T3 Approvals: short design

A floating card that shows T3 Code approval requests above every window, so a
thread never sits blocked unnoticed. Inspired by Vibe Notch, not tied to the notch.

## Behaviour

- Top right, above all windows and Spaces, never takes keyboard focus.
- Stays until answered. Disappears when the request is answered in T3 instead.
- Leads with what the command does in plain words (delete, replace, write, edit, move,
  push, run and so on), with real paths and whether each file already exists. Then the
  agent's own note, then why approval was needed. The full command is one click away.
- Shows how long the agent's current run has been going and how long this request has waited.
- When the thread's first message names one plan file, shows how many of its checkboxes are
  ticked. That is the agent's own bookkeeping, so it can lag behind the work.
- Allow means once. "Always allow" stays in T3.
- Agent questions show "Open in T3" only.
- Starts at login. One sound when something new arrives.
- Says so when it cannot reach T3, rather than failing silently.

## How it works

- **Reading:** polls `~/.t3/userdata/statev2.sqlite` once a second, read-only. The
  connection is opened and closed per poll so it never pins T3's WAL.
- **Answering:** sends `runtime-request.respond` to T3's local WebSocket
  (`/ws?orchestrationProtocol=2`). The port comes from `server-runtime.json`.
- **Token:** `t3 auth session issue` with only `orchestration:operate`, one day,
  kept in memory, never written to disk.

Both are T3 internals (checked against 0.1.16), so a T3 update can break them.

## Safety calls

- Buttons ignore clicks for a moment after the card's request changes, so a second
  click cannot approve something unread.
- Only live `command` requests proven to be a whole shell command get Allow and Deny. T3
  also uses that kind for tools it does not know, so the proof is a matching shell record
  in T3, or a matching Bash call in Claude's own log. Every other kind, and any
  request T3 attaches a warning or push hooks to, is "Open in T3".
- The list of actions is worked out from the command text on this Mac, never by a model or
  from the agent's note. What it cannot follow it says so, and then shows the full command.
- The list aims to leave no step out. Only programs and options believed to just read are
  grouped under "Only read". Anything else gets its own line, as "Run ..." when its effect is
  not known. This is a reading aid: a command written to deceive could still hide work in it.
- Deletes show the full path when it can be worked out, and say so when it can't. Other steps shorten paths inside the starting folder.
- A path that depends on a value or folder that cannot be worked out is marked "exact
  location unknown". Code written inside a command (Python, Node) is listed as not checked.
- Steps that act on a whole folder (git, publish, scripts) name it when it is not the one
  the agent started in, and name settings given to them, such as DATABASE_URL.
- The list is worked out again every second while the card waits, since files can appear or
  go. If it or the request changes, the buttons ignore clicks for a moment again.
- Invisible and direction-changing characters in a command are shown as codes.
