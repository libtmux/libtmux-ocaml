# Compatibility

The compiler target is **OCaml 5.5.2**, exactly pinned. Older compilers are
outside this implementation's scope. The development tools are Dune 3.25.0
and opam 2.6.1.

The implementation supports Linux and **tmux 3.3a–3.8**, including every
intermediate release. CI tests only the two endpoints, 3.3a and 3.8. Option and
format catalogs cover the entire range. Current evidence covers specific
components; final suite qualification has a separate acceptance gate. The table
records the exercised fixtures, not every possible cleanup path.

| Component | 3.3a | 3.8 |
| --- | --- | --- |
| Owned fixture teardown | PASS | PASS |
| Exact Boolean pane filters | PASS | PASS |
| Argument and metadata byte codecs | PASS | PASS |
| Split control framing and command groups | PASS | PASS |
| Bound graph capture and ordinary client teardown | PASS | PASS |
| Replacement-daemon rejection | PASS | PASS |
| Private-file capture and failed-save callbacks | PASS | PASS |
| Eio waiter cancellation and retained outcomes | PASS | PASS |
| Blocking cancellation and bounded drain | PASS | PASS |
| Command and lane admission limits | PASS | PASS |
| Environment bytes, scopes and read-process lifecycle | PASS | PASS |
| Scoped options and built-in hook execution | PASS | PASS |
| Current client names and detach-request semantics | PASS | PASS |
| Interactive attachment, cancellation and child exit | PASS | PASS |
| Versioned format availability and generated APIs | PASS | PASS |
| Native operation inventory | PASS | PASS |
| Data/Gap/End, stream limits and recovery | PASS | PASS |
| Installed stream-gap walkthrough | FAIL | FAIL |
| Rendered waits and future-byte matching | PASS | PASS |
| Owned programs: refusal below 3.7; from 3.7 literal arguments, exit, signal, stop and removal | PASS | PASS |
| Blocking/Eio workspace preconditions and compensation | PASS | PASS |
| Public workspace bootstrap on fresh/existing daemons | PASS | PASS |
| Installed workspace CLI, receipts, interruption and output faults | PASS | PASS |
| Literal workspace guide and owned teardown | PASS | PASS |
| Native workspace interruption caller and guide | PARTIAL | PASS |
| Final suite qualification | UNVERIFIED | UNVERIFIED |

The [stream-gap walkthrough](streaming.md#recover-after-a-gap) reported an
unknown operation outcome after its recovery output on tmux 3.3a in
[hosted run 42516374421](https://github.com/libtmux/libtmux-ocaml/actions/runs/42516374421).
A bounded diagnostic reproduced the failure with the owned daemon no longer
alive. Its exit cause remains unresolved. Earlier component passes do not
establish that the affected workload is safe.

On tmux 3.8, the same walkthrough exited with status 2 in
[hosted run 42533145236](https://github.com/libtmux/libtmux-ocaml/actions/runs/42533145236).
Its harness captured but did not include the program's output in the raised
exception, so the failure's cause is unestablished. That run passed the ordinary
native component suite before failing the installed example. Keep this result
separate from the earlier 3.3a daemon-exit evidence; it does not prove the same
cause. The example runner now includes captured output and the original cause
when a program fails or times out. Later passing runs do not close either
finding.

The [workspace interruption caller](workspace-recovery.md) passes installed
compensation and foreign-link preservation checks on both endpoints. Its literal
guide also passes. An earlier tmux 3.3a consumer-harness readiness command exited
with status 1 before releasing the creation hook. That failure did not retain
the command's captured output, so its cause remains unestablished. The current
runner retains command, consumer and cleanup diagnostics. Later passing cases
do not close the earlier readiness finding; the 3.3a cell remains partial.
Installed checks verify compensated pane exit, seed topology and client counts.
The foreign-link control renames the created session and requires the ID-based
postcondition to report failure while preserving foreign content.

The current matrix uses only OCaml 5.5.2 and tmux 3.3a/3.8. Pure assertions
check version rejection and catalog availability across the supported range.
Intermediate releases remain supported without separate runtime CI cells;
earlier runtime results remain evidence for their tested workloads. Development
tmux 3.8a does not replace the published 3.8 cell. PID-acquisition races and
malformed replies after writing pass deterministic fault checks with real Linux
child processes. Cancellation at each capture transfer step and unresolved-buffer
receipts also pass on the
recorded release fixtures. Ready I/O still checks its deadline; busy pipes
cannot bypass the timeout. These results remain evidence for those tested cases.

Owned-child cleanup sends TERM, allows a 200 ms cooperative grace, then sends
KILL if necessary and reaps the child. The policy covers control, read-process
and terminal helpers; it never sends these signals to the daemon. Eio waits
allow other fibers to progress. The grace applies per helper, not to the whole
client, and cannot bound uninterruptible kernel work or scratch-file completion.
Caller-owned `Cleanup` reports retain secondary process and descriptor failures
without replacing native cancellation or the primary exception. Independent
releases are still attempted. A failed KILL only permits a nonblocking exit
check; an unconfirmed exit is reported as `Unreaped_child`. Concurrent Eio
client closes await one retained teardown result. The Eio runtime owns its pipe
ends explicitly and joins their readiness waiters before closing them. Process
I/O rechecks closure after yielding, preventing access to reused descriptors.
A private Eio process owner keeps its reaper alive through cancellation and
switch release; callers join its completed teardown. Shutdown regressions cover
both Eio's Linux and POSIX backends on Linux. This does not add platform support.
New commands and subscriptions are rejected as soon as client close starts.
Connection and subscription teardown also retain one completion: overlapping
Eio callers join it, and later calls preserve its failure.

The shutdown regression checks stopped helpers and helpers that survive TERM
and input closure, while keeping the parent and its Eio switch alive to verify
reaping. These are injected helper failures, not naturally reproduced hangs in
a supported tmux daemon. Blocking readiness uses `poll`; ready reads, ready
writes and deadlines work above descriptor 1100. Terminal attachment and
cancellation also have high-descriptor evidence on the previously tested
3.3/3.3a/3.4/3.8 fixtures. See the
[architecture's cleanup boundary](dev/adr/0001-native-ocaml-suite.md#share-protocol-semantics-while-preserving-each-runtimes-cancellation).

`Program` needs tmux 3.7 or newer. On an older daemon `Program.start`,
`Program.with_` and `program_state` return `Error.Unsupported_version` before
they send a command, so nothing is created. The `program-argv` and
`program-owned` entries of `capabilities.json` record 3.7 as their first
release, and the refusal reads those entries. An older tmux is refused for
two reasons, and this library works around neither:

- Through 3.6b a pane tmux keeps often loses the end of a large output.
  Before it closes the terminal of a program it collected, tmux looks for
  pending bytes only where the pane has a pipe open
  ([`window_pane_destroy_ready`](https://github.com/tmux/tmux/blob/3.6b/window.c#L370-L384));
  from 3.7 it
  [looks on every pane](https://github.com/tmux/tmux/blob/3.7/window.c#L372-L384).
  The table records local measurements of how often a program that prints the
  numbers 1 to 5000 and exits with status 7 lost the end in 200 runs, each
  started and read with the commands `Program` sends, on one loaded Linux
  machine. No reproducer script is checked into the repository; the counts move
  with load, and the status was 7 in every run
  ([libtmux/central issue 35](https://github.com/libtmux/central/issues/35)).

  | tmux | 3.3a | 3.4 | 3.5a | 3.6 | 3.6b | 3.7 | 3.7c | 3.8 |
  | --- | --- | --- | --- | --- | --- | --- | --- | --- |
  | end missing | 99 | 141 | 98 | 124 | 165 | 2 | 2 | 2 |

- A tmux older than 3.6 can report a finished program as still running
  ([libtmux/central issue 38](https://github.com/libtmux/central/issues/38)).

From 3.7, `Program` reads a program's exit from a pane tmux keeps with
`remain-on-exit`. The exit status and signal are exact. The end of the
program's output is not: when a program exits right after writing, what it
wrote last can still be missing from the screen, on every tmux release it was
measured on, 3.7 through 3.8. tmux marks the pane exited when it collects the
program
([`server_child_exited`](https://github.com/tmux/tmux/blob/3.7/server.c#L484-L507))
and closes the terminal unless it then sees bytes pending. Why written bytes
are not yet pending when tmux looks is not established.

It is a race, from local measurements on one loaded Linux machine against
private servers with no checked-in reproducer script. A program that printed one
short line and exited lost it in none of 120 runs on 3.7, 1 of 300 on 3.7c and 2
of 620 on 3.8. The end of a 23 KB burst was missing in 3 of 100 runs on 3.7, 2
of 100 on 3.7c and 5 of 300 on 3.8. A pipe opened on the pane before the program
started still lost the end in 1 of 100 runs on 3.7c.

`Program.screen` therefore returns the rows tmux rendered and does not promise
the end of the output. A program whose last output matters stays until that
output is on the screen, as the native suite's program does. `Program.stop`
signals the one process tmux started, so a program that leaves children behind
is finished when that first process is; removing the pane then hangs up
whatever still holds its terminal. tmux keeps the terminal open for such a child
when bytes were pending as it collected the program. `Program.wait` and `stop`
then wait at most a quarter of a second more before they return the exit. tmux
also keeps it open while a `pipe-pane` command has output to read, and throws
that output away with the pane. `wait` then goes on until its timeout, and
`stop` until its grace ends.

`Program` tells its own process from one another client started in the pane
with `respawn-pane`, and returns `Error.Respawned` for any other. It compares
the process ID and the start command the pane reports with those tmux reported
in the exchange that started the program. tmux 3.7 reports the ID after the
program has ended
([`format.c` at 3.7](https://github.com/tmux/tmux/blob/3.7/format.c#L2280-L2287)).
tmux 3.8 reports none once the pane's terminal is closed
([`format.c` at 3.8](https://github.com/tmux/tmux/blob/3.8/format.c#L2580-L2585)),
which leaves the start command. On 3.8 these therefore read as the program:

- A process that has ended and was started with the program's own command, as
  `respawn-pane` without a command does. Its exit and screen are reported, and
  `stop` removes the pane.
- A process started with that command that runs on but has closed its terminal.
  `wait` and `stop` return `Error.Deadline_exceeded`, and `stop` removes the
  pane. The process is not signalled and runs on.
- Either process, started with any command, when the program's own is over
  16 KiB. tmux can take a second to print a command near the size limit,
  so a long one is not compared.
- A pane that `respawn-pane -E` emptied. Emptying hangs up a running program,
  and that is the exit reported, but the screen can show another client's text.
  When the program had ended before, and `wait` had not returned yet, its exit
  is lost: `wait` and `stop` return `Error.Deadline_exceeded`. `stop` removes
  the pane.

tmux 3.8a [forgets the terminal](https://github.com/tmux/tmux/blob/3.8a/spawn.c#L461-L462)
of a pane it empties. `Program` takes a pane without one for a respawned pane,
although the clients [do not accept that release yet](https://github.com/libtmux/libtmux-ocaml/issues/6).

The near-limit [mixed workload](benchmarking.md#mixed-commands-stream-pressure-and-membership-changes)
reproduces a tmux 3.4 daemon crash in the control-client detach notification
path. The exact 3.8 source includes the upstream null-state guard. An earlier
3.3 observer-command failure remains unattributed. Passing ordinary client
checks does not close either mixed-workload failure.

tmux 3.2 through 3.8 also abort the daemon with `fatal: not enough data` when a
control client leaves, or is set to ignore output, while a queued output block
is unwritten and its pane prints again. `control_write_output` in `control.c`
advances the client's offsets past the pending bytes, and `control_append_data`
then finds fewer bytes than the block records. It is a race, so the failure
rate depends on load: 20 of 20 and 19 of 20 runs of a 100-round
close-while-echoing regression killed the daemon on 3.8 and 3.3a, and 8 of
1200 runs of the stream-recovery walkthrough did under CPU load on 3.8. A
subscription lane now pauses each pane it observed before closing; pausing
discards the queued blocks. This guards the port only. Other control clients
that disconnect mid-output can still trigger the abort.

tmux 3.5 through 3.7c can also crash, with every session, when a control client
leaves while `run-shell` in a hook of its last command still runs and then
prints. tmux 3.8
[checks for a client that is gone](https://github.com/tmux/tmux/blob/3.8/control.c#L506-L513).
`Program` has the daemon remove a pane from a client of its own, so an
`after-kill-pane` hook cannot do this. Command groups also wait for a trailing
`start-server` reply after their `display-message` marker and defer errors from
a creation reply, so a marker or creation hook finishes before the client
closes. Hooks of any command can still trigger this crash when a caller's own
deadline, cancellation, or client close stops the client before the hook ends.

The `program-argv` entry stays at `3.7` and covers `Program.start` and
`Program.with_` (see draft [libtmux/central issue 32](https://github.com/libtmux/central/issues/32));
`Spawn.Exec` carries literal arguments on existing `Client` creation calls
from tmux 3.3a onward.

The I/O packages require Linux 5.3 or newer for pidfds (`pidfd_open` arrived in
5.3 and `pidfd_send_signal` in 5.1), the same PID namespace as the daemon, and
shared local scratch storage. A socket pathname does not prove those
conditions. Each connection has its own generation; a replacement daemon never
inherits old targets. Closing a client releases its own processes and leaves
the daemon running.

The blocking client accepts a scoped `Cancellation` token that another domain
or systhread can cancel. It drains admitted work before raising
`Cancellation.Cancelled`. The drain has at most one exchange timeout from
detection; subsequent owned-child cleanup has its separate cooperative grace.
The operation handle retains success, failure or uncertainty. Eio cancellation
releases the waiter immediately while a client-owned fiber drains the work.
Local scratch I/O must finish in either case; Eio performs it on a system
thread. Filesystem failures have a distinct error from transport disconnects.

Pane PIDs and client terminal heights can be absent. The model exposes these as
options; a control client without a started terminal has no reported height.
tmux itself sanitizes names on older releases and rejects some names on newer
releases. Captures preserve the observed value rather than reconstructing the
argument originally submitted by another client.

Control commands use ASCII escapes for non-ASCII bytes because tmux 3.3's
command-string lexer can confuse a signed `0xff` byte with EOF. Metadata uses
tmux's `q` format modifier and preserves physical newlines. A fixed read probe
detects the additional visual escaping used by tmux 3.4 before decoding it.
Control clients must request UTF-8 mode so locale-dependent sanitization cannot
alter captured bytes.

An end guard acknowledges a command. Completion requires the operation's
postcondition or a following marker on its lane. A control client may exit
with status 1 after an earlier command failed, even when later commands and
shutdown succeeded. Tests retain that distinction.

The optional JSON codec supports the scalar pane registry and Boolean nodes
from Java's [`libtmux.filter/1`](query-interchange.md) at revision
`e8a39689d8d60968ac978a1dd2a89c6112333896`. Numeric operands
use signed 32-bit bounds. Regex, relationship documents, numeric membership
and native extension fields remain unsupported in this wire schema.

Reproduce native checks with the commands in
[CONTRIBUTING.md](../.github/CONTRIBUTING.md), against binaries built from the
official release archives.

Environment reads use a bounded read-only process on the same daemon. The
client checks its reported PID and the original pidfd after collecting the
complete response. Values may contain control-marker text without entering
the control parser. Replacement, malformed data, truncated output and capacity
failures never become a successful empty table. This route does not execute
mutations or reconnect the primary lane.

Scoped options preserve scalar types, sparse array indexes and local versus
inherited entries. Bulk inherited enumeration follows tmux and includes only
built-ins; `read_option` resolves a named inherited user option. Descriptors are
recorded for every supported release in the [option catalog](options.md). tmux
fills the lowest unused indexes when appending array elements.

Hook commands keep names and arguments separate. Built-in hook arrays report
synchronous failures; earlier effects remain after a later command fails. Named
`@` hooks can be configured, read and removed, but `run_hook` rejects them because
tmux may hide parse failures in the server log. Hooks that print arbitrary output
remain outside the supported control transport contract.

Captured client names belong to a connection generation but may be reused within
it. Operations address the client currently bearing that name. A detach request
confirms command processing, not peer exit; callers need separate exit evidence.
Switching an existing client does not create a new terminal.

`Terminal.attach_current` opens an interactive terminal against an explicit
endpoint and session ID. This separate utility is unbound: an ID can refer to a
different daemon if the endpoint changes. It accepts no captured target and
never retries or starts a daemon. Both backends wait for the terminal client to
exit and reap it on cancellation. Supplied terminal streams remain caller-owned.

The generated [format catalog](formats.md) records exact-release availability
and callback contexts. Local `Formats.lookup` distinguishes captured values,
missing values, unacquired fields and fields unsupported by that release.
It does not perform arbitrary format acquisition. Generated
[operation conveniences](operations.md) share the same command constructors
between Unix and Eio; the installed-consumer test exercises both adapters.
