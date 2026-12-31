# 0081: The daemon keeps running what should run

- Date: 2026-12-31
- Decision: proposed
- Implementation: planned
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
2. **One loop keeps it true.** When a part should run, is down, and no command is working on it, the daemon starts that part alone. A launch, a login, a crash and a reload all use this loop. The daemon sends itself no Start.
3. **A Stop lasts until a Start.** The daemon records which parts a person stopped, and reads that when it launches. A crash, an update or a restart of the Mac therefore does not undo a Stop. A Stop of everything records all three parts, and a Stop of the proxy or the tunnels records that one. A Stop of DNS alone is not recorded, because it already turns DNS off in the settings ([0015](0015-save-before-apply.md)). With a second record, DNS turned on again in the settings file would stay off.
4. **The record changes when the work is done.** A Stop is recorded once the part is down, and a Start once the part runs. A command that failed, or that a crash cut off, changes nothing. A Stop that had to keep DNS answering ([0053](0053-keep-dns-serving-while-a-service-uses-it.md)) is therefore not recorded for DNS, and the next launch serves DNS again.
5. **A record that cannot be saved does not refuse a Stop**, as in 0015. The client is told that the Stop will not outlast a restart. A record that cannot be read counts as empty, with an event that says why.
6. **A part that cannot start is tried again**, every 30 seconds and after each reload. The other parts run meanwhile. The daemon stays up, so `pmctl status` can name the part and the reason.
7. **The daemon ends with an error only when it cannot run at all:** its settings cannot be read, or another writer holds them.
8. **A client's command stays a command.** A Start that fails or is overtaken is reported and never replayed, as 0035 says. The loop acts only on a part that already should run.

The record is a small file beside the settings, `stopped.json`. It is not a setting: `config.json` and `platform.json` stay as they are, as 0080 requires. The host is its only writer.

This replaces item 9 of 0080 and the first of its consequences. The rest of 0080 stands. The app's own in-process host does not run the loop. It goes away when the app becomes the daemon's client ([0002](0002-daemon-first-ownership.md)).

### Why this fits the code

The host already holds a permission and a Stop's fence for each part (`RuntimeModuleIntent.enabled` and `.fenced`). A Start that is overtaken puts both back as they were. So when the daemon sets the permission at launch, instead of sending a Start, an overtaken start leaves "should run" standing and the loop tries again. When a person starts a part that was off, the same rule leaves it off. 0035 needs no exception.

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

None yet. A throwaway prototype of items 1, 2 and 6, about 30 lines in the host, ran against the fake Mac of `pm-sim daemon-control` on 2026-12-31. It did not include the record of items 3 to 5.

| What happened during the launch | Proxy | DNS | Tunnels |
| --- | --- | --- | --- |
| Nothing | running | running | running |
| Everything stopped | stopped | stopped | stopped |
| Settings reloaded | running | running | running |
| DNS turned off | running | stopped | running |
| The proxy's port was taken | trying | running | running |
| The port was freed | running | running | running |

The Mac's DNS setting matched the DNS column each time.

Does not prove: the record on disk, a real Mac, launchd, or a part that fails after it ran for a while.

## Open questions

- Item 3 is the owner's choice: whether a Stop lasts until a Start, as proposed, or only until the next login.
