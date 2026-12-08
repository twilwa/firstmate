# Silence alert

A Firstmate home can go deaf without any agent noticing: its watcher stops, or its wakes sit unhandled, while the session that should act on them is wedged or gone.
Nothing inside that session can report this, so `bin/fm-silence-check.sh` runs from a timer outside every agent session and files the alert into the owner's own list of held calls.

## What it reports

A home is silent while it needs supervision (`fm_supervision_status` in `bin/fm-supervision-lib.sh`) and either of these is at least 15 minutes old:

- its watcher beat, so nothing is watching its work;
- its oldest unacknowledged wake, wherever it sits in the queue, so something is watching but nobody is handling what it found.

A home that does not need supervision is never silent.
A home with no watcher beat at all is dated from the first check run that found none, so it is reported once it has gone 15 minutes without one.
The second condition matters because a home whose watcher keeps running while its session is deaf keeps a fresh beat.

For each silence episode the check files one captain hold in the affected home through `bin/fm-captain-hold.sh`, so the call appears on the owner's held-call list, and in a secondmate home it also reaches the parent channel through that script.
The hold says, in plain words, which home went silent, what went silent, since when in UTC, and what to do: restart that home's session.
Each episode files under a task id no earlier episode used, and the check records the episode before filing, so a run stopped between the two retries the same hold rather than filing a second.
While the episode lasts, no second hold is filed, even if the owner closes the first one.
When the home is healthy again, or no longer needs supervision, the check closes a still-open hold on recorded evidence, never as if the owner had answered, and a later silence starts a new episode.

## Opting in

The check is disabled by default.
A home opts in by creating `config/silence-alert` ([configuration](configuration.md#silence-alert-configsilence-alert) owns its lines), and the operator installs a timer that runs the check for the homes it should watch.
Both steps are deliberate, so a fleet update installs the script without enabling anything.

Review a home first with a dry run, which prints what would be filed, pushed, or closed, and whether the hold owner can file in that home, and changes nothing:

```sh
bin/fm-silence-check.sh --dry-run ~/firstmate ~/secondmates/<mate>
```

To run it every five minutes as a user-level systemd timer, copy [`examples/fm-silence-check.service`](examples/fm-silence-check.service) and [`examples/fm-silence-check.timer`](examples/fm-silence-check.timer) into `~/.config/systemd/user/`, set the service's `ExecStart` to this checkout and the homes to watch, then run `systemctl --user daemon-reload` and `systemctl --user enable --now fm-silence-check.timer`.
The timer does not run with your shell's environment, so the service sets `Environment=PATH` to directories that resolve `tasks-axi` and `jq`; without them every real run fails to file, and a dry run under the same PATH reports it.
One timer can list every home on the machine; each home keeps its own episode record and lock, so overlapping runs never file twice.
The lock is reclaimed only once the run that took it is gone, and a lock the check cannot take for any other reason fails the run instead of skipping the home quietly.

## Pushing the alert

The hold waits on the owner's list until someone looks.
To also push the alert once per episode, add active-alert channel directives to `config/silence-alert`, in the grammar [`wedge-alarm.md`](wedge-alarm.md#channels) documents, for example a `command:` line that posts a note to a phone app.
The push reuses the shared notifier (`bin/fm-alert-notify-lib.sh`), so it is bounded, best-effort, and never logs the configured command.
The push is recorded before it is sent, so it reaches each channel at most once per episode: a run stopped mid-send never sends it again, and a send that fails is not retried.

## Limits

- The check sees only the homes its timer lists, on the machine where the timer runs.
- A silence shorter than the window, or between two timer runs, is not reported.
- Restarting the session is left to the owner; the check never touches a session, a watcher, or any other state of the home besides its own records and the hold.

`tests/fm-silence-check.test.sh` covers filing, either condition, an old wake behind newer queue rows, a home that never beat, the not-needed home, one hold per episode, a new task when the need returns, an interrupted filing, the evidence-backed close and its retry when the hold cannot be read, the push and its record-first order, the check lock, a home path holding shell syntax, the dry run and its hold-owner probe, and a home that did not opt in.
