# ConduitDaemon

The daemon entry point: argument and config loading, signals, `--print-status` output and the resident wait. The runtime policy it runs is `RuntimeHost` in `Sources/ConduitRuntime/`, with the ownership rules in that target's `AGENTS.md`.

- Keep policy out of this target. A lifecycle, reconcile or observer rule belongs in `ConduitRuntime`. This target only composes the host.
- Inject process concerns here and nowhere else: pass `startedAt` and `terminalExit`, and pass production collaborators explicitly.
- `exit` is called from this file only.
- Take the state root first. `acquireStateRoot` runs before any load, migration, seed, journal restore or host construction, and a busy or refused root exits with its `config.state_root_*` event on stderr (decisions 0017 and 0028). The session is pinned for the process, and `RuntimeHost` takes it, never a raw environment.
- Open the control socket through `keepRunning`, which first puts the recorded Stops in force, and close it last. A client reads a vanished socket as a finished stop, and a socket that cannot open must not keep the daemon from serving (decisions 0080 and 0081).
- End with an error only when the daemon cannot run at all: its settings are unreadable or another writer holds them. A part that cannot start is the loop's to retry (`RuntimeHostKeeper`, decision 0081).
