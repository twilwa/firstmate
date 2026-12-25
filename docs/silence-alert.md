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

## When the parent is the silent one

A secondmate's hold and its own escalations travel only through its parent, so while the parent is silent nobody reads them.
For an opted-in secondmate whose parent is on the same machine, the check therefore also looks at the parent, whether or not the parent opted in.
It pushes one alert when all of these hold:

- the parent is silent, by the same two conditions as above;
- the parent's channel holds a line from this secondmate that the parent has not read, and that line is either:
  - a decision or blocker that is still open, as the parent's own open-decision list would count it, at least 15 minutes old counted from the latest wording, with no `[until=]` date on it still in the future; or
  - a `failed:` line at least 15 minutes old that no later resolution with its key has closed.

Decisions come from the shared decision fold.
A `failed:` line opens no decision, so it is pushed as an event of its own: only a later `resolved` line with its key closes it (a keyless failure has the key `default`), and it stops counting once the parent has read past it.

The alert names both homes, since when the parent has been silent, and what to do, but never quotes the escalation, whose text is written for another agent.
One stall is pushed once: a secondmate stays quiet when the parent's own alert was sent during that stall, or when another home in the same timer already reported it.
A record from an earlier stall, an alert that failed to send, or a push turned off with `off` keeps nobody quiet.
A new stall, or a new escalation after the parent read the one already pushed, pushes again.
A secondmate whose parent binding cannot be read fails the run and says so, while its own silence is still checked.
The parent's files are only read: its read position, queue, and records are never changed.

## Opting in

The check is disabled by default.
A home opts in by creating `config/silence-alert` ([configuration](configuration.md#silence-alert-configsilence-alert) owns its lines), and the operator installs a timer that runs the check for the homes it should watch.
Both steps are deliberate, so a fleet update installs the script without enabling anything.

Review a home first with a dry run, which prints what would be filed, pushed, or closed, and whether the hold owner can file in that home, and changes nothing:

```sh
bin/fm-silence-check.sh --dry-run ~/firstmate ~/secondmates/<mate>
```

To run it every five minutes as a user-level systemd timer, copy [`examples/fm-silence-check.service`](examples/fm-silence-check.service), [`examples/fm-silence-check.timer`](examples/fm-silence-check.timer), and [`examples/fmsilence.slice`](examples/fmsilence.slice) into `~/.config/systemd/user/`, set the service's `ExecStart` to this checkout and the homes to watch, then run `systemctl --user daemon-reload` and `systemctl --user enable --now fm-silence-check.timer`.
The timer does not run with your shell's environment, so the service sets `Environment=PATH` to directories that resolve `tasks-axi` and `jq`; without them every real run fails to file, and a dry run under the same PATH reports it.
One timer can list every home on the machine; each home keeps its own episode record and lock, so overlapping runs never file twice.
The lock is reclaimed only once the run that took it is gone, and a lock the check cannot take for any other reason fails the run instead of skipping the home quietly.

## Surviving a starved host

The check must run on the host that is too starved to run the homes it watches, so the example service runs in its own slice, `fmsilence.slice`, with a 256 MB memory floor and a high CPU and IO weight.
A run needs about 40 MB of its own, and the rest of the floor keeps the tools it starts in the page cache.

How much that protects depends on which manager runs it, because cgroup memory protection counts only as far as every ancestor grants it, and a limit on an ancestor still applies:

- In the **user manager** the slice sits inside your own user slice.
  The CPU weight counts against your other user units, but the memory floor does nothing unless the ancestors (`user-<uid>.slice` and `user@<uid>.service`) carry one too, and a `MemoryHigh` on the user slice throttles the check together with the workers that filled it.
- In the **system manager** the slice is a sibling of `user.slice`, so its floor counts and no user slice limit reaches it.
  Use this where workers can fill the user slice: copy the same three files into `/etc/systemd/system/`, add `User=<your user>` under `[Service]`, replace every `%h` with your home directory (there it names root's), then run `systemctl daemon-reload` and `systemctl enable --now fm-silence-check.timer` as root.

The service also bounds each run at four minutes, because a hung run would keep the timer from starting the next one.

## Pushing the alert

The hold waits on the owner's list until someone looks.
In a secondmate home it also waits on the parent, so a secondmate that should be heard while its parent is silent needs a push channel.
To also push the alert once per episode, add active-alert channel directives to `config/silence-alert`, in the grammar [`wedge-alarm.md`](wedge-alarm.md#channels) documents, for example a `command:` line that posts a note to a phone app.
The push reuses the shared notifier (`bin/fm-alert-notify-lib.sh`), so it is bounded and never logs the configured command.
The push goes out before the hold is filed, so a backlog tool or a parent that is stuck cannot hold it back.
A secondmate home with no directives of its own uses the ones in its same-machine parent's `config/silence-alert`; with none there either, a dry run says so, and a run that finds an unread escalation under a silent parent fails rather than staying quiet.
A push counts once at least one channel takes it, so a `command:` must exit 0 when its message is sent.
When none does, the run fails and the next one sends again.
For the home's own silence the attempt is recorded before it is sent, so a run stopped mid-send never sends it again.
An escalation stuck in a silent parent is recorded only after its push was taken, so a run stopped mid-send can send that one twice.

## A session stopped by a usage limit

A Claude session that hits a usage limit may run no further turn until the limit resets, even for a wake already queued.
The session's own turn-end hook therefore pushes one alert as soon as it sees the limit, through the directives in that home's `config/silence-alert`, without waiting for the timer or the 15-minute window.
With no channel directive in that file, the hook's record is the only outcome and nobody is alerted; here a secondmate home does not use its parent's directives.
Claude reports a usage limit and a short-lived rate limit the same way, so either one alerts.
Each stop pushes at most once: unlike the silence check, a failed push is not retried within the same stop.
The next turn that ends successfully clears the record, so the next stop alerts again.
If the record cannot be created, the alert is still pushed, and a repeated limit error can push it again.
The header of `bin/fm-claude-stop-autoarm.sh` owns the record.

## Limits

- The check sees only the homes its timer lists, on the machine where the timer runs.
- Two runs started by hand at the same moment for different secondmates of one silent parent can each push, because the parent's files are never written; one timer checks its homes in turn and never overlaps itself.
- A silence shorter than the window, or between two timer runs, is not reported.
- A secondmate on another machine than its parent cannot see what its parent has read, so only its own silence is checked, through its own directives.
- A line the parent has read but not acted on is not reported as unread; the parent's open decisions carry it.
- Restarting the session is left to the owner; the check never touches a session, a watcher, or any other state of the home besides its own records and the hold.

`tests/fm-silence-check.test.sh` covers filing, either condition, an old wake behind newer queue rows, a home that never beat, the not-needed home, one hold per episode, a new task when the need returns, an interrupted filing, the evidence-backed close and its retry when the hold cannot be read, the push, its record-first order, and its independence from the hold, the parent's channel, the unread escalation and the unread failure under a silent parent, records from earlier stalls, failed and turned-off pushes, an unreadable parent binding, the check lock, a home path holding shell syntax, the dry run and its hold-owner probe, and a home that did not opt in.
