# Submit actions and retain their outcomes

Observations are local values. Client calls perform explicit I/O, and mutations
use targets bound to the source that produced them. Closing a client releases
its own transports. tmux then applies its configured lifetime. A daemon the program started with
`with_private_daemon`, as [the standalone programs](showcases.md) do, ends when
that scope ends, and `Client.kill_server` stops any daemon the client is bound to.

The [layout program](../examples/native_build.ml) creates a session, splits its
first pane and adds a logs window. It passes argv through `Spawn.Exec`, a working
directory and an environment value. `Spawn.Shell` explicitly requests shell
code. `send_text` is literal input; `send_keys [Key.Enter]` is a separate action.

A creation response returns the reported session, window and pane IDs without
an extra graph capture. Only the resource requested by that command is newly
created. A split's returned session and window are pre-existing containers.

## Choose a backend

Use `Libtmux_unix.Client` in a blocking script. Use `Libtmux_eio.Client` inside
an application-owned Eio switch, supplying the process manager and monotonic
clock. Clients are affine to their connecting domain. Immutable captured values
can be read from other domains; live client handles cannot move between them.

The Eio backend has client-owned workers for command draining and stream
reading. A cancelled waiter does not abandon a written request. Local scratch
filesystem work runs on a system thread. The blocking backend supports scoped
cancellation tokens signalled from another domain or systhread.

| Recovery concern | Eio | Blocking Unix |
| --- | --- | --- |
| Cancel one caller | Eio cancellation scope around `Client.await` | `Cancellation.with_` token passed to `Client.await` |
| Return after cancellation | The waiter raises while a client-owned fiber drains admitted work | The call drains before raising; one exchange timeout after detection bounds transport work |
| Inspect an outcome | `Operation.inspect`, on the connecting domain | `Operation.inspect`, on the connecting domain |
| Release resources | Close the client inside its application-owned switch | Close the client after the call returns |

The blocking bound covers transport draining. Local scratch I/O must still
finish before the call returns.

Captures, reads and subscriptions share the client's payload budget and process
slots. The [capacity guide](streaming.md#plan-shared-capacity) shows their combined
reservations and how to leave headroom for service operations.

Eio `Client.close` rejects new commands and subscriptions as soon as it starts
and withdraws the commands tmux was not yet sent. It then waits for `Program`
calls that are starting or ending a program, however many there are. It gives up
when none of them gets further, neither an exchange with tmux nor a call ending,
for the longest grace of a call in progress and eight exchange timeouts.
Concurrent closes wait for one shared teardown, and a later close keeps an
earlier failure, so a closed client does not prove its resources were released.
Check the client's `Cleanup` report for secondary failures.

The [complete recovery example](recovery.md) cancels an active waiter, awaits
the same retained operation and checks server state before its next mutation.

## Distinguish acknowledgement from completion

`submit` validates and reserves capacity without writing. Retain the operation
handle before awaiting it. `Operation.inspect` reads its state without I/O:
queued, not started, written, acknowledged, finished, or outcome unknown.

A reply can acknowledge a command while hooks or its completion marker remain
outstanding. Sending keys confirms tmux accepted input; it does not prove a
terminal program consumed it or completed work. A detach request does not prove
the peer exited. Use the relevant postcondition, rendered wait or external exit
signal for the task.

Expected failures use `result` and `Error.t`. Backend cancellation propagates
as cancellation. An uncertain result retains reported creation IDs and unresolved
owned buffers; it never becomes an instruction to retry the mutation.

When Eio's daemon watcher closes a connection, an in-flight operation retains
`Error.Disconnected` as its cause. An idle-reader failure retains its library
error. Explicit client closure uses `Error.Closed`. Inspect the retained receipt
to distinguish these reasons; each can leave an admitted mutation uncertain.

`Client.cleanup` keeps process and descriptor cleanup diagnostics after closure.
Pass a `Cleanup.create ()` report as `~cleanup` before connecting to keep them
through failed setup or cancellation; terminal attachment and workspace
bootstrap take the same option. `Cleanup.inspect` returns the phase, typed
error, original exception and backtrace without I/O.

- A report holds at most 64 entries, counts the rest, and belongs to its
  creating domain.
- Cleanup attempts every independent release even when one fails.
- A primary exception keeps its identity and backtrace; secondary failures go
  to the report. With no primary failure, the first unrecovered cleanup failure
  is returned or raised.
- A recovered fallback can still leave a diagnostic: failing to open a child
  pidfd skips the TERM grace, forces termination and keeps an `Open_pidfd`
  issue.
- If forced termination cannot confirm exit without blocking, the report holds
  `Unreaped_child`; that does not prove the resource was released.

The [recovery example](recovery.md) keeps its report outside connection lifetime.

## Run a program to its exit

`Program.start` in either backend runs an executable with literal arguments in a
new detached window of a session you choose. tmux executes the program itself:
no shell reads its name or an argument. A name without a slash is looked up in
the `PATH` of `environment`, else of the session or the daemon. The pane is told
to keep its exit before the program starts, so a program that exits at once is
still observed. A program needs tmux 3.7 or newer: on an older daemon
`Program.start` and `Program.with_` return `Error.Unsupported_version` and
create nothing.

A start that fails after tmux created the window removes the window. A failure
that closes the client cannot, such as the unknown outcome of a failing hook of
the daemon or of a reply without the new window's IDs, and the error does not
name the window. What stays depends on the step that failed:

- Until tmux is told to keep the pane's exit, the last step before the program
  starts, the window closes by itself after eight exchange timeouts, rounded up
  to a second. That needs a `sleep` the daemon can find and a `remain-on-exit`
  that does not keep new windows.
- Between that step and the start of the program, the window stays with a dead
  pane.
- Once the program has started, it runs on in its window. Its pane stays after
  it ends.

tmux can take longer than the client's exchange timeout, one second by default,
to read a command with thousands of arguments, and a timeout closes the client.
Connect with a longer `timeout` before you start such a program.

- `Program.wait` follows the program's process and returns `Exited status` or
  `Signaled signal`. A timeout leaves the program running. A child the program
  left behind can hold the terminal open while it writes: `wait` then returns
  the exit after a quarter of a second, and the screen can still change. tmux
  reports a program it could not execute as an exit too: status 1 when arguments
  were given, 127 for a missing program started alone, and 126 when a standalone
  program is not executable. While a `pipe-pane`
  command of another client still reads the pane's output, `wait` goes on until
  that has all of it, at most until its timeout, and then returns the exit.
- `Program.screen` reads the visible rows of the program's pane; after `wait`
  that is the final screen. Standard output and standard error are merged and
  rendered there: escape sequences are dropped, trailing spaces are trimmed on
  each row, carriage returns overwrite in place, soft-wrapped lines become one
  row per screen row, invalid UTF-8 bytes are replaced with U+FFFD in UTF-8
  control mode, and whichever screen (normal or alternate) is active at the
  pane's current window size is returned. Rows that scrolled away are not
  included, and the end of the output can be missing when the program exits
  right after writing it.
- Inputs are bounded before a window is created: more than 4096 arguments, more
  than 256 environment entries, an environment name or value over 65,536 bytes,
  total environment data over 1 MiB or a command over 1 MiB return
  `Error.Capacity`; invalid names or a NUL byte return `Error.Invalid_input`.
- `Program.stop` sends TERM, then KILL after a grace period, returns how the
  program ended and removes its pane. The session and its other windows stay.
  Removing the pane cuts off what a `pipe-pane` command did not read within that
  grace: call `wait` first, with the time the command needs.
- `Program.with_` starts a program, runs a function on it and stops it on
  every exit of that function. That needs the client: if it closed while the
  function still ran, or a failed exchange closed it, the program runs on and
  its pane stays.

Cancelling the fiber of an Eio `start`, `stop` or `with_` ends the program and
removes its pane before the cancellation is raised. A start whose window tmux
was not yet asked for only ends. The cleanup needs no free command slot and goes
ahead of the client's queue. For `start` and `stop` it takes at most fourteen
exchange timeouts. For `with_` it is at most the program's grace period and
sixteen exchange timeouts. Eight of them are for the daemon to remove the pane,
and start again whenever the pane of another call goes.

When the client's switch ends or another fiber closes it, the client stays open
for that cleanup. A start still in progress at that moment ends its program too
and returns `Error.Closed`. A close that reaches its limit goes on, and what it
gave up on stays: the pane, and the program if it still ran. Two cancelled
scopes that close each other's client reach that limit. A close by the function
of `with_`, or by any fiber that function forked, does not wait for that call. A
program that `start` returned runs on when the client closes.

Another client can respawn the program's pane. The pane then belongs to the
process that client started: `wait`, `screen`, `stop` and `with_` return
`Error.Respawned`, and leave that process and its pane alone. A handle that
found this once goes on saying so. `stop` and `with_` still end a program that
outlived its terminal. An exit `wait` has returned stays known. tmux 3.8 hides
some respawns once the new process has ended or closed its terminal;
[Compatibility](compatibility.md) lists them.

The [program example](../examples/native_program.ml) starts a shell with one
literal argument, waits until its output is on the screen, lets it exit and
prints the first screen row and the exit status:

<!-- example: examples/native_program.ml#run -->

```ocaml
open Libtmux
module Client = Libtmux_unix.Client
module Program = Libtmux_unix.Program

let fail error = failwith (Format.asprintf "%a" Error.pp error)
let get = function Ok value -> value | Error error -> fail error

(* The program prints its argument and exits with status 3 once it has read
   one line. No shell reads the argument, so the space and the [$] arrive as
   they are. *)
let script = "printf 'got: %s\n' \"$1\"; read -r _; exit 3"
let argument = "a b; $HOME"

let run client session =
  Program.with_ client ~session ~program:"/bin/sh"
    [ "-c"; script; "sh"; argument ] (fun program ->
      let target = Program.pane program in
      let pane =
        match
          Snapshot.find_pane
            (get (Client.capture client))
            (Pane.Target.id target)
        with
        | Some pane -> pane
        | None -> failwith "program pane is absent from the capture"
      in
      (* Output is on the screen before the program is told to exit. *)
      let shown = "got: " ^ argument in
      ignore (get (Client.wait_for_text client pane ~text:shown));
      get (Client.send_keys client target [ Key.Enter ]);
      let exit = get (Program.wait program) in
      let screen = get (Program.screen program) in
      (exit, List.hd (String.split_on_char '\n' screen.bytes)))
```

```console
$ opam exec -- dune exec examples/native_program.exe -- tmux
```

```text
screen: got: a b; $HOME
exit status: 3
```

Drive an interactive program with `Client.send_text` and
`Client.wait_for_text` on `Program.pane`, as the example does with
`Client.send_keys`. [Compatibility](compatibility.md)
records why older releases are refused and when the screen can miss the end of
a program's output, which happens on every tmux release measured.

## Recover deliberately

A replacement daemon retires the connection generation. Reconnect explicitly,
capture again and establish cardinality before choosing a fresh target.
Old captured values remain readable, but their targets cannot silently move to
the new server.

Partial effects can remain after a later hook or command failure. Inspect the
retained receipt and current server state. Compensate only resources whose
creation is proven. A snapshot is an observation over an interval, and a
selection followed by mutation is not an atomic transaction.

Use the [recovery walkthrough](recovery.md) to follow this sequence through a
complete installed program, including cleanup of its own pane.

See [streaming](streaming.md) for Data/Gap/End and bounded queues, and
[compatibility](compatibility.md) for hook, PID-namespace and scratch-file
constraints. [Guide](README.md) · [API](api.md)
