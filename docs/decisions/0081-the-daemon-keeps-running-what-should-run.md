# 0081: The daemon keeps running what should run

- Date: 2026-12-31
- Decision: accepted (owner, 2026-12-31, #590)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The daemon starts by sending itself one Start of the proxy, DNS and the tunnels. A Start is a command: it runs once, and it ends whole when anything newer touches one of its parts ([0035](0035-whole-request-lifecycle-validation.md)). That is right for a person's click. It is wrong for a program that should keep the network up:

- **DNS turned off while the daemon starts** leaves the proxy off too. The daemon stays up with everything off. This happened in 6 of 6 simulator runs on the code of #589. `pmctl` cannot cause it, because it only stops everything. The app could, once it is the daemon's client.
- **A reload while the daemon starts** ends that Start. #589 sends it again, up to three times. 0035 says that no Start is replayed.
- **A taken proxy port** ends the daemon with an error, and DNS and the tunnels with it. launchd then tries the whole daemon again. Meanwhile `pmctl` has nothing to ask for the reason.

[0080](0080-stop-and-start-everything.md) also left open whether a `pmctl stop` outlasts a crash. Today it does not: the restarted daemon sends itself the same Start.

The four have one cause. The daemon does not know what should run. It only knows which command came last.

## Decision

1. **What should run is what the settings turn on, minus what a person stopped.** The host knows this for the proxy, DNS and the tunnels separately.
2. **One loop keeps it true.** When a part should run, is down, and no command is working on it, the daemon starts that part alone. A launch, a login, a crash and a reload all use this loop. The daemon sends itself no Start. A reload that turns DNS off stops DNS through the same loop. That stop saves nothing, because the settings already say it.
3. **A Stop lasts until a Start.** The daemon records which parts a person stopped, and reads that when it launches. A crash, an update or a restart of the Mac therefore does not undo a Stop. A Stop of everything records all three parts, and a Stop of the proxy or the tunnels records that one. A Stop of DNS alone is not recorded, because it already turns DNS off in the settings ([0015](0015-save-before-apply.md)). With a second record, DNS turned on again in the settings file would stay off.
4. **The record changes when the work is done.** A Stop is recorded once the part is down, and a Start once the part runs. A command that failed, or that a crash cut off, changes nothing. A Stop that had to keep DNS answering ([0053](0053-keep-dns-serving-while-a-service-uses-it.md)) is therefore not recorded for DNS, and the next launch serves DNS again.
5. **A record that cannot be saved does not refuse a Stop**, as in 0015. The client is told that the Stop will not outlast a restart. A record that cannot be read counts as empty, with an event that says why.
6. **A part that cannot start is tried again**, every 30 seconds and after each reload. The other parts run meanwhile. The daemon stays up, so `pmctl status` can name the part and the reason. When a start is refused because the settings file changed after it was read, the loop reads the file again, as the next launch would. Otherwise nothing could start until someone sent a reload.
7. **The daemon ends with an error only when it cannot run at all:** its settings cannot be read, or another writer holds them.
8. **A client's command stays a command.** A Start that fails or is overtaken is reported and never replayed, as 0035 says. The loop acts only on a part that already should run.

The record is a small file beside the settings, `stopped.json`. It is not a setting: `config.json` and `platform.json` stay as they are, as 0080 requires. The host is its only writer.

This replaces item 9 of 0080 and the first of its consequences. The rest of 0080 stands. The app's own in-process host does not run the loop. It goes away when the app becomes the daemon's client ([0002](0002-daemon-first-ownership.md)).

### Why this fits the code

The host already holds a Stop's fence for each part (`RuntimeModuleIntent.fence`), and a Start that fails or is overtaken puts it back as it was. So a part without a fence should run, and still should after a start that was overtaken: the loop tries again. When a person starts a part that was off and that fails, the same rule leaves it off. 0035 needs no exception.

The record is the saved form of the fence. No second model of the state is needed. `startAtLaunch`, its three attempts and its count of commands are deleted.

## Alternatives

- **Repair the launch Start.** It would restart only the parts that no newer command took. That needs rules for each kind of overtaking, repeats a Start against 0035, and still leaves a taken port and the crash question open.
- **Let the daemon exit and launchd try again.** It is the least code. Every retry stops DNS and the tunnels, restores the Mac's settings and applies them again, and nobody can ask why.
- **Replace every command with a change of what should run.** One mechanism would then serve clients too. It would replace 0035 to 0037 and their tests, and a client could no longer learn what became of its own command. The benefit is small once the loop exists.
- **A Stop that lasts until the next login.** A Stop someone forgot would end by itself. It needs a second rule, and the network changes at a login with nobody asking for it. A crash and a login would then behave differently.
- **Save the Stop in the settings.** A Stop for five minutes would then change the user's DNS setting, which 0080 rejected.

## Consequences

- After a `pmctl stop`, Conduit stays off also after the Mac restarts, until someone starts it. The menu bar icon and `pmctl status` show it as stopped.
- A daemon that stays up with a part down is no longer visible as a failed launchd job. The events and the status have to say it.
- The loop's own starts move the lifecycle revision. A client's Start that meets one is refused as stale and has to be sent again.

## Invariants and verification

- Whatever command comes at whatever moment of the launch, each part ends up running exactly when it should: `pm-sim` holds the launch at each command to the Mac and sends each Stop, Start and reload there.
- A Stop that was reported as done is still in force after the daemon is killed and started again. A Start that was reported as done is too.
- A daemon killed in the middle of a Stop or Start comes back with that part as it was before the command, or as the command wanted it.
- A part that cannot start takes no other part down.
- With nothing to do, the loop makes no command to the Mac and writes nothing.

The design is disproved if the loop ever starts a part that a person stopped, or if two parts must start together to be safe.

## Implementation evidence

- [`RuntimeHostKeeper`](../../Sources/ConduitRuntime/RuntimeHostKeeper.swift) is the loop and the writer of the record (items 2 to 6). It looks again whenever a command ends, a part changes state or settings are adopted, so it needs no polling. The three parts start at the same time.
- [`RuntimeModuleIntents`](../../Sources/ConduitRuntime/RuntimeModuleIntent.swift) says what each part should do and which Stops to record (items 1, 3 and 4).
- [`StopRecordFile`](../../Sources/PlatformMac/StopRecordFile.swift) reads and writes `stopped.json`. No log or audit file can be directed at it ([0028](0028-fixed-writable-state-filenames.md)).
- A Stop that could not be recorded ends as `stop-unsaved`, and `pmctl stop` says so (item 5).
- [`ConduitDaemon`](../../Sources/ConduitDaemon/ConduitDaemon.swift) runs the loop with `--start-runtime`. Without it the daemon starts nothing by itself, so it neither reads nor writes the record.
- A failed start no longer loses its reason. The host used to stop the failed part once more, which replaced the reason with "stopped". `pmctl status`, and the app's menu, now go on showing it (item 6).
- The settings file is the person's. A reload that turned DNS off while a Start was under way was forgotten, and the next Start wrote DNS on again. `observeDurableDNS` now keeps the newer value. The fault is older than this decision, and starting the parts one by one made it likely.
- A Stop of DNS is kept in the settings file, not in the record. When another part's Start was saving at that moment, the Stop's save was given up, and DNS was back at the next launch ([run 52971962056](https://github.com/srps/Conduit/actions/runs/52971962056)). The save now waits up to 5 seconds, as a Start does ([0065](0065-a-start-waits-for-the-store.md)). If it still cannot save, the Stop says so.

Evidence:

- [`pm-sim daemon-keeps-running`](../../Sources/pm-sim/DaemonKeepsRunningScenario.swift) launches a host on a fake Mac and sends one of ten actions while the launch waits for one of its 12 commands to the Mac, for each action and each command, and once more after the launch. Then it launches a second host. The parts that run, the Mac's DNS and the record are right every time. It also covers a record that cannot be read or written, a taken port, a settings file changed without a reload, a Mac that refuses its own DNS servers back, and the idle loop. A run under the thread sanitizer, which changes the timing, found the two faults in reading and writing the settings during a start.
- [`test-daemon-control.py`](../../scripts/test-daemon-control.py) does it with the built programs. It kills the daemon right after a reported `pmctl stop` and `pmctl start`, and in the middle of them, and starts the next one.
- [`RuntimeHostKeeperTests`](../../Tests/ConduitTests/RuntimeHostKeeperTests.swift) take a running part down behind the host's back, and [`RuntimeModuleIntentTests`](../../Tests/ConduitTests/RuntimeModuleIntentTests.swift) cover what is recorded at each step of a Stop and a Start, and that no write undoes an edit.

Does not prove: launchd, a real Mac with managed DNS, or that the last record reaches the disk when the Mac loses power.

## Open questions

- None. The owner chose that a Stop lasts until a Start (#590).
