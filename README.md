# T3 Approvals

A floating Mac card for [T3 Code](https://t3.codes) approval requests. When an agent
needs permission to run a command, the card appears above your other windows, lists
what the command would do in plain words, and lets you press Allow or Deny.

<img src="docs/card.png" width="400" alt="The card: an agent's request, the list of steps it would take, and the Allow and Deny buttons">

This is an unofficial project. It is not made or endorsed by the T3 Code team.

## Before you rely on it

The list of steps is a reading aid, not a safety guarantee. The app works it out from the
command text and can miss something or get it wrong, and a command written to deceive
could hide work under "Only read". It does not check Python, Node or
other code written inside a command, or what a script does when it runs. If you are
unsure, open the full command on the card or press Deny.

It also depends on undocumented parts of T3 Code, and has only been tested with version
0.1.16 on one Mac, with Claude as the agent. A T3 Code update can break it. The card
shows a message when it can't read requests or find T3 Code, but check T3 Code itself if
something seems stuck.

## Install

You need macOS 14 or later, T3 Code, and Xcode 16 or later.

```sh
git clone https://github.com/drip-tejas/t3-approvals.git
cd t3-approvals
./install.sh
```

The script builds the app on your Mac, puts it in `~/Applications` and starts it. It also
starts at login. To update, run `git pull` and then `./install.sh` again. To remove it, run
`./install.sh uninstall`.

## Using it

- Allow approves the request once. "Always allow" is only available in T3 Code.
- Questions from an agent, and requests the card can't safely answer, only show
  "Open in T3".
- Drag the card to move it. The hand icon in the menu bar shows how many requests are
  waiting, and can hide the card until something new arrives. It makes no sound,
  since T3 Code has its own.
- If you quit the app, it stays closed until you open it from `~/Applications` or next log in.

## What it reads and sends

Everything stays on your Mac. The app reads T3 Code's local database, and Claude's session
logs in `~/.claude/projects` to find the agent's note and the folder a command runs in. It
opens both read-only.

To send your answer, it asks T3 Code's own command line tool for an access token and connects
to T3 Code on `127.0.0.1`. The token has T3 Code's `orchestration:operate` permission, which
covers more than answering requests, but answers are all this app sends. The app keeps the
token in memory. It is labelled "T3 Approvals card", lasts a day, and is not cancelled
when you uninstall the app (find it with `~/.t3/bin/t3 auth session list`, then use `revoke` with its id).

[docs/design.md](docs/design.md) explains how it works and why.

## Contributing

Run the tests with `swift test`. If the card describes a command wrongly, an issue with
the command and what the card said is the most useful report. Remove anything private
from the command first.

I share this as is and can't promise support.

## Licence

[MIT](LICENSE)
