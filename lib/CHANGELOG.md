# Changelog

## Unreleased

- Add `Endpoint.from_env` to resolve `LIBTMUX_SOCKET_PATH`, `LIBTMUX_SOCKET`,
  `TMUX` and tmux's `default` socket without starting a daemon.
- Add the core `libtmux` package: snapshots and queries over sessions, windows
  and panes, typed commands, and option and format catalogs for tmux 3.3a
  through 3.8.
- Add `Program` with the exit types of a program, and `Command.Program_state`
  and `Operations.program_state` to read them from a pane tmux retained. They
  need tmux 3.7 or newer. (#24)
- Breaking: `Error.t` gains `Respawned` and `Command.view` gains
  `Program_state`. An exhaustive match on either needs a case for it. (#24)
- `Exec` with a program and no arguments starts it through `/usr/bin/env`, or
  through `/bin/sh` when its name contains `=`. (#24)
- Add `Command.Kill_server` and `Operations.kill_server`, a command without a
  reply that stops the whole tmux server.
