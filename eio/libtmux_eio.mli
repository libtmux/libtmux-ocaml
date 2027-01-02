(** Concurrent Linux tmux clients using the application's Eio scheduler.

    Client methods perform I/O unless documented otherwise. Captured
    {!Libtmux.Snapshot} observations and retained {!Operation.inspect} remain
    local. Clients belong to the connecting domain. Closure releases their owned
    resources; tmux applies its configured daemon lifetime.

    See {!Client} for acquisition and commands, {!Operation} for cancellation
    outcomes, {!Subscription} for bounded future output, and {!Program} for a
    program the caller starts and owns until it exits.
    {!val-with_private_daemon} starts a daemon the caller owns for one scope.
    The
    {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/streaming.md}streaming
     guide} demonstrates application-owned switches, cancellation and continuity
    gaps. *)

module Cleanup = Libtmux_unix.Cleanup
(** Domain-owned cleanup diagnostics shared with the blocking backend. Supply a
    report before setup to inspect secondary failures after native cancellation.
    No scheduler is needed to inspect a report. *)

module Rendered = Libtmux.Captured_text

(** Interactive attachment using borrowed application streams. This utility
    addresses the current daemon explicitly and does not reuse captured targets.
*)
module Terminal : sig
  val attach_current :
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?read_only:bool ->
    ?update_environment:bool ->
    ?stdin:_ Eio.Flow.source ->
    ?stdout:_ Eio.Flow.sink ->
    ?stderr:_ Eio.Flow.sink ->
    process_mgr:_ Eio.Process.mgr ->
    Libtmux.Endpoint.t ->
    session:Libtmux.Session.Id.t ->
    (unit, Libtmux.Error.t) result
  (** Run an interactive terminal client until exit, using the application's
      process manager and standard streams unless explicit flows are supplied.
      [stdin] must be backed by a terminal descriptor; a pipe-backed flow is
      rejected by tmux. Select the exact ID on the daemon currently listening at
      [endpoint], without a captured target, binding, retry or daemon startup.

      Environment updates and read-only mode default to false. Clear inherited
      [TMUX] and [TMUX_PANE]. Cancellation propagates after terminating and
      reaping this client; it does not stop the daemon. Cooperative TERM gets
      200 ms of grace before forced termination, while other fibers can run.
      Scheduling and kernel completion can add time. Success proves terminal
      client exit. Diagnostics go to [stderr]; borrowed flows stay open. Supply
      [cleanup] before the call to retain secondary failures after cancellation.
  *)
end

(** A retained admitted command. A cancelled waiter does not erase its eventual
    success, failure or uncertainty. *)
module Operation : sig
  type 'a t

  type cleanup_receipt = {
    cause : Libtmux.Error.t;
    owned_buffers : string list;
    created : Libtmux.Created.t list;
  }
  (** [created] retains IDs reported before a later hook or completion failure.
      It does not prove those resources still exist or authorize retry. When the
      daemon watcher retires an in-flight operation, [cause] retains
      {!Libtmux.Error.Disconnected}. Idle-reader failures also retain their
      library cause instead of becoming an explicit client-close reason. *)

  type 'a state =
    | Queued
    | Not_started
    | Written
    | Acknowledged
    | Finished of ('a, Libtmux.Error.t) result
    | Outcome_unknown of cleanup_receipt

  val id : 'a t -> string

  val inspect : 'a t -> ('a state, Libtmux.Error.t) result
  (** Read without I/O, including after client closure. Owning domain only. *)

  val cancel : 'a t -> (unit, Libtmux.Error.t) result
  (** Remove unsent work. A written request remains owned and drained by the
      client. *)

  val await_stage :
    'a t -> [ `Written | `Acknowledged ] -> ('a state, Libtmux.Error.t) result
  (** Wait for the named stage or a terminal state. Acknowledgement does not
      establish completion. Cancelling this observer leaves the operation alone.
  *)
end

(** Bounded future-byte observation with Data/Gap/End and local cursors. Polling
    is local; waiting and admission belong to the backend. *)
module Subscription : sig
  type t

  val poll : t -> (Libtmux.Output.event option, Libtmux.Error.t) result
  (** Remove a queued event without I/O, on the owning domain. *)

  val next :
    ?timeout:float -> t -> (Libtmux.Output.event option, Libtmux.Error.t) result
  (** Await one event, defaulting to a one-second deadline. [None] follows a
      consumed End. A deadline keeps the subscription active. Eio cancellation
      closes it, releases its lane when unused, and propagates. *)

  val close : t -> (unit, Libtmux.Error.t) result
  (** End an active subscription with Cancelled and discard pending data.
      Preserve an already ended subscription's terminal reason. Concurrent calls
      join the same cleanup, including reaping a lane when it becomes unused;
      later calls retain cleanup failures. Borrowed clients and the daemon
      remain alive. {!poll} can still read the terminal event. *)

  val wait_for_bytes :
    ?timeout:float ->
    t ->
    text:string ->
    (Libtmux.Output.cursor, Libtmux.Output.wait_error) result
  (** Consume future observed bytes through a match, with a maximum 64 KiB
      nonempty pattern. Match across Data boundaries and return its end cursor.
      Gaps end matching. This searches neither rendered text nor history. A
      deadline leaves the subscription active; cancellation closes it. *)
end

(** An explicit generation-bound connection. Applications retain ownership of
    the endpoint choice and resource lifetime. *)
module Client : sig
  type t

  val connect :
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?timeout:float ->
    sw:Eio.Switch.t ->
    process_mgr:_ Eio.Process.mgr ->
    mono_clock:_ Eio.Time.Mono.t ->
    Libtmux.Endpoint.t ->
    (t, Libtmux.Error.t) result
  (** Attach to an existing local Linux daemon in the same PID namespace and
      shared filesystem. Pass {!Libtmux.Endpoint.from_env} [()] for default
      server selection or {!Libtmux.Endpoint.socket_path} /
      {!Libtmux.Endpoint.named_socket} for an explicit socket. Requires pidfd
      support. Default exchange timeout: one second. All client calls belong to
      the connecting OCaml domain. Initial and auxiliary attachments suppress
      tmux's [update-environment] behavior. The client closes when [sw] ends, as
      {!close} does. *)

  val cleanup : t -> Cleanup.t
  (** Read the supplied report or the client's fresh default without I/O.
      {!Cleanup.inspect} remains available after close. *)

  val source : t -> Libtmux.Source.t
  (** Read the retained endpoint, daemon PID and connection generation without
      I/O. *)

  val version : t -> string
  (** Read the bound daemon's observed version without I/O. *)

  val subscribe :
    ?session:Libtmux.Session.target ->
    ?capacity_bytes:int ->
    ?capacity_events:int ->
    t ->
    Libtmux.Pane.t ->
    (Subscription.t, Libtmux.Error.t) result
  (** Acquire verified coverage through one shared lane per session; choose the
      least observed session ID unless supplied. A client-owned reader delivers
      future bytes without application callbacks. Default queue bounds are 1
      MiB/1024 events; max 16 subscribers and eight total client lanes, sharing
      the 32 MiB payload budget. Queue capacities remain reserved while empty;
      captures and reads need additional scratch space and can return
      {!Libtmux.Error.Capacity} below the subscriber-count limit. See the
      {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/streaming.md#plan-shared-capacity}shared
       capacity guide} for combined reservations and process slots.

      Overflow or coverage/layout changes emit Gap then End. Data starts after
      admission's marker, with no snapshot/history barrier, automatic reconnect
      or silent cursor reuse. New admission returns [Error Libtmux.Error.Closed]
      once {!close} starts. *)

  val wait_for_text :
    ?timeout:float ->
    ?scratch_dir:string ->
    t ->
    Libtmux.Pane.t ->
    text:string ->
    (Rendered.t, Libtmux.Error.t) result
  (** Subscribe and capture the screen immediately, then recapture on output.
      Membership/overflow gaps establish fresh coverage in the same binding.
      Maximum pattern: 64 KiB. Return captured rendered text containing it;
      transient text may be missed. Deadlines are checked between bounded
      acquisitions, whose I/O retains the client exchange timeout. Cancellation
      propagates and releases the subscription. A cleanup failure cannot replace
      an earlier error or cancellation; inspect {!cleanup} for secondary
      failures. Otherwise cleanup failure prevents success or renewed coverage.
      No history/barrier guarantee. *)

  val submit :
    t -> 'a Libtmux.Command.t -> ('a Operation.t, Libtmux.Error.t) result
  (** Validate and reserve bounded capacity without I/O. Return
      [Error Libtmux.Error.Closed] once {!close} starts. *)

  val await : 'a Operation.t -> ('a, Libtmux.Error.t) result
  (** Cancellation propagates as Eio cancellation. Store the handle outside the
      cancelled fiber: the client drains written work independently, and the
      eventual result remains inspectable. *)

  val run : t -> 'a Libtmux.Command.t -> ('a, Libtmux.Error.t) result
  (** Submit and await an explicit command. Retain a separate submitted handle
      when the outcome must remain inspectable after caller cancellation. *)

  val capture : t -> (Libtmux.Snapshot.t, Libtmux.Error.t) result
  (** Acquire a complete immutable graph over an interval. Conflicting or
      disappearing entities fail capture; they do not become empty relations.
      The returned values remain readable after client closure. *)

  val capture_text :
    ?scratch_dir:string ->
    t ->
    Libtmux.Pane.t ->
    start:int ->
    end_:int ->
    (Rendered.t, Libtmux.Error.t) result
  (** Inclusive ordinary screen rows, using a bounded private file transfer.
      Qualified local scratch storage must be shared with the daemon. *)

  (* BEGIN GENERATED OPERATIONS *)
  val rename_window :
    t -> Libtmux.Window.target -> name:string -> (unit, Libtmux.Error.t) result
  (** Set the global window name. Every session link observes the new name on
      its next capture; existing snapshots retain the old value. *)

  val rename_session :
    t -> Libtmux.Session.target -> name:string -> (unit, Libtmux.Error.t) result
  (** Set the session name, rejecting a conflicting existing name. Bound IDs
      remain usable; existing snapshots retain their captured names. *)

  val switch_client_at :
    ?update_environment:bool ->
    t ->
    Libtmux.Client_name.t ->
    session:Libtmux.Session.target ->
    (unit, Libtmux.Error.t) result
  (** Switch the client currently bearing this name to the bound session.
      Environment updates are disabled by default. This can move either a
      terminal client or a control client; it does not open a new terminal. *)

  val request_detach_client_at :
    t -> Libtmux.Client_name.t -> (unit, Libtmux.Error.t) result
  (** Request detachment of the client currently bearing this name. Success
      confirms request processing, not peer exit. Detaching the library's own
      primary lane can lose the response and retire its generation. *)

  val refresh_client_at :
    ?status_only:bool ->
    t ->
    Libtmux.Client_name.t ->
    (unit, Libtmux.Error.t) result
  (** Request a redraw; no terminal-rendering completion is implied. *)

  val resize_control_client_at :
    t ->
    Libtmux.Client_name.t ->
    width:int ->
    height:int ->
    (unit, Libtmux.Error.t) result
  (** Set a control client's reported size. tmux rejects terminal clients. *)

  val send_text :
    t -> Libtmux.Pane.target -> text:string -> (unit, Libtmux.Error.t) result
  (** Literal bytes, without an implicit Enter. NUL is rejected at admission. *)

  val send_keys :
    t ->
    Libtmux.Pane.target ->
    Libtmux.Key.t list ->
    (unit, Libtmux.Error.t) result
  (** Send named tmux keys in order, without an implicit Enter. Use {!send_text}
      for literal bytes rather than key interpretation. *)

  val wait_for : t -> string -> (unit, Libtmux.Error.t) result
  (** Wait on a named tmux semaphore using a dedicated bound lane. *)

  val signal : t -> string -> (unit, Libtmux.Error.t) result
  (** Signal a named tmux semaphore, releasing a waiter or retaining the signal
      for a later {!wait_for}. This does not signal an OS process. *)

  val capture_environment :
    ?hidden:bool ->
    t ->
    Libtmux.Environment.scope ->
    (Libtmux.Environment.t, Libtmux.Error.t) result
  (** Acquire a bounded table through a read-only command process. Its response
      must identify the bound daemon while the original pidfd remains live.
      Unsupported external variable names fail decoding; they are not omitted.
  *)

  val set_environment :
    ?hidden:bool ->
    t ->
    Libtmux.Environment.scope ->
    name:string ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Set a local environment value for future pane processes. [hidden] defaults
      to false; hidden values remain internal to tmux. Existing processes keep
      their environment. *)

  val unset_environment :
    t -> Libtmux.Environment.scope -> string -> (unit, Libtmux.Error.t) result
  (** Remove the local entry, allowing a global value to apply to future panes.
  *)

  val remove_environment :
    t -> Libtmux.Environment.scope -> string -> (unit, Libtmux.Error.t) result
  (** Store a removal marker, excluding the variable from future panes. *)

  val capture_options :
    ?include_inherited:bool ->
    t ->
    Libtmux.Options.scope ->
    (Libtmux.Options.t, Libtmux.Error.t) result
  (** Acquire one bounded option table, excluding hooks. The default includes
      only local entries. Inherited table enumeration includes built-ins;
      inherited user options require [read_option] with their explicit name.
      Built-in descriptors cover every supported release from tmux 3.3a through
      3.8; other versions return {!Libtmux.Error.Unsupported}. *)

  val read_option :
    ?include_inherited:bool ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (Libtmux.Options.value option, Libtmux.Error.t) result
  (** Read one exact name, including user-option inheritance. [None] means no
      entry under the selected policy. An invalid target remains an error. The
      default follows inheritance; this does not identify the defining parent
      scope. *)

  val set_option :
    ?index:int ->
    ?append:bool ->
    t ->
    Libtmux.Options.scope ->
    name:string ->
    Libtmux.Options.scalar ->
    (unit, Libtmux.Error.t) result
  (** Validate the scope and scalar kind before admission. Array values require
      an index, or [append:true]. Without an index, tmux splits appended text
      using the option's separator and fills the lowest unused indexes. Text is
      literal; tmux format expansion is disabled. Hooks use a separate
      operation. *)

  val unset_option :
    ?index:int ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Remove a local override or one array element. Global built-ins reset to
      their tmux defaults; this does not recursively unset child overrides. *)

  val clear_option_array :
    t -> Libtmux.Options.scope -> string -> (unit, Libtmux.Error.t) result
  (** Set a local empty array, masking inheritance. *)

  val capture_hooks :
    t -> Libtmux.Options.scope -> (Libtmux.Options.t, Libtmux.Error.t) result
  (** Capture locally configured built-in hooks. Command values are tmux's
      printed representation, retained as data. *)

  val read_hook :
    ?include_inherited:bool ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (Libtmux.Options.value option, Libtmux.Error.t) result
  (** Read an exact hook name. Inheritance is included by default; [None] means
      no entry under the selected policy. Missing targets remain errors. *)

  val set_hook :
    ?index:int ->
    ?append:bool ->
    t ->
    Libtmux.Options.scope ->
    name:string ->
    Libtmux.Hook.command list ->
    (unit, Libtmux.Error.t) result
  (** Set a hook to a nonempty command list. Without an index, replace the whole
      hook array, or fill the lowest free index when appending. An explicit
      [@name] custom hook stores command text as a user option; it requires
      complete replacement and has no array indexes. [read_hook] returns its
      [Libtmux.Options.Text] value; bulk hook capture includes built-ins.
      Commands may cause arbitrary tmux effects when triggered. Hooks that print
      output are outside the supported control transport contract. *)

  val remove_hook :
    ?index:int ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Remove the local hook or one indexed array entry. An inherited hook may
      become effective again; this does not stop work it already started. *)

  val run_hook :
    t -> Libtmux.Options.scope -> string -> (unit, Libtmux.Error.t) result
  (** Run the effective hook in an explicit session, window or pane context. A
      successful result follows completion of its synchronous command queue.
      Background work started by a hook has its own lifetime. A later hook
      failure returns an uncertain outcome; preceding effects remain. Named [@]
      hooks return [Unsupported] because tmux can hide their parse failures in
      the server log. Configuration and inspection remain available. *)

  val create_session :
    ?window_name:string ->
    ?width:int ->
    ?height:int ->
    ?spawn:Libtmux.Spawn.t ->
    t ->
    name:string ->
    unit ->
    (Libtmux.Created.t, Libtmux.Error.t) result
  (** Create a detached session on the bound daemon. Name collisions fail. *)

  val create_window :
    ?index:int ->
    ?name:string ->
    ?spawn:Libtmux.Spawn.t ->
    t ->
    Libtmux.Session.target ->
    (Libtmux.Created.t, Libtmux.Error.t) result
  (** Create detached, rejecting an occupied explicit index. *)

  val split_pane :
    ?size:Libtmux.Geometry.size ->
    ?spawn:Libtmux.Spawn.t ->
    t ->
    Libtmux.Pane.target ->
    direction:Libtmux.Geometry.direction ->
    (Libtmux.Created.t, Libtmux.Error.t) result
  (** Create a detached pane beside the target and return the IDs reported by
      tmux. Omitted [size] lets tmux choose the split; tmux rejects splits when
      no space remains. *)

  val break_pane :
    ?name:string ->
    t ->
    Libtmux.Pane.target ->
    session:Libtmux.Session.target ->
    index:int ->
    (Libtmux.Created.t, Libtmux.Error.t) result
  (** Move the pane into a new window at an explicit session index. An occupied
      destination fails. The returned IDs describe the resulting context; the
      pane itself already existed. *)

  val kill_session :
    t -> Libtmux.Session.target -> (unit, Libtmux.Error.t) result
  (** Remove the session and its window links. Windows with no other links and
      their panes are destroyed. Removing the last session may stop tmux. *)

  val kill_window : t -> Libtmux.Window.target -> (unit, Libtmux.Error.t) result
  (** Destroy the window, all its session links and every contained pane. This
      acts on the global window, not a single contextual link. *)

  val kill_pane : t -> Libtmux.Pane.target -> (unit, Libtmux.Error.t) result
  (** Destroy the target pane and its running process. tmux removes a window
      that becomes empty and may remove its now-empty sessions. *)

  val kill_server : t -> (unit, Libtmux.Error.t) result
  (** Stop the whole tmux server: destroy every session and window and close
      every client. The command has no reply. A backend reports success when the
      daemon it is bound to has exited, then retires its own connection; other
      clients of that daemon see it disconnect. *)

  val select_window_at :
    t -> Libtmux.Session.target -> index:int -> (unit, Libtmux.Error.t) result
  (** Operate on the session's current index at execution, not an old link
      incarnation. *)

  val unlink_window_at :
    ?allow_kill:bool ->
    t ->
    Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Without [allow_kill], tmux rejects removal of the last link to a window.
  *)

  val link_window :
    t ->
    Libtmux.Window.target ->
    session:Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Add a session-specific link to the global window at [index], rejecting an
      occupied index. The source window and its panes stay shared. *)

  val move_window_at :
    t ->
    Libtmux.Session.target ->
    from_index:int ->
    session:Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Move the source session's current link at [from_index]. Destination
      collisions fail. *)

  val select_pane : t -> Libtmux.Pane.target -> (unit, Libtmux.Error.t) result
  (** Make the pane active in its containing window. This does not open or
      attach a terminal client. *)

  val set_pane_title :
    t -> Libtmux.Pane.target -> title:string -> (unit, Libtmux.Error.t) result
  (** Set the pane title as literal text, without tmux format expansion. A
      running terminal application can subsequently replace the title. *)

  val resize_pane :
    ?width:int ->
    ?height:int ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. tmux can constrain the result to the
      available layout. Capture again to observe the actual dimensions. *)

  val resize_window :
    ?width:int ->
    ?height:int ->
    t ->
    Libtmux.Window.target ->
    (unit, Libtmux.Error.t) result
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. Client-size and window-size policies can
      affect subsequent sizing. *)

  val select_layout :
    t ->
    Libtmux.Window.target ->
    Libtmux.Layout.t ->
    (unit, Libtmux.Error.t) result
  (** Apply a preset or validated custom layout to the window. Pane geometry
      follows tmux layout rules; capture again to observe the result. *)

  val cycle_layout :
    t ->
    Libtmux.Window.target ->
    [ `Next | `Previous ] ->
    (unit, Libtmux.Error.t) result
  (** Select the next or previous tmux preset layout for this window. *)

  val move_pane :
    ?size:Libtmux.Geometry.size ->
    t ->
    Libtmux.Pane.target ->
    beside:Libtmux.Pane.target ->
    direction:Libtmux.Geometry.direction ->
    (unit, Libtmux.Error.t) result
  (** Move the source pane beside another pane, optionally setting the split
      size. Both targets must belong to the same bound generation. An emptied
      source window is removed by tmux. *)

  val swap_panes :
    t ->
    Libtmux.Pane.target ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Exchange pane positions without exchanging their identities or running
      processes. Both targets must belong to the same bound generation. *)

  val rotate_panes :
    t ->
    Libtmux.Window.target ->
    [ `Forward | `Backward ] ->
    (unit, Libtmux.Error.t) result
  (** Rotate pane positions in the selected direction. Pane identities and
      running processes remain attached to their panes. *)

  val zoom_pane : t -> Libtmux.Pane.target -> (unit, Libtmux.Error.t) result
  (** Toggle the window's zoom state around this pane. *)

  val respawn_pane :
    ?kill_running:bool ->
    t ->
    Libtmux.Pane.target ->
    Libtmux.Spawn.t ->
    (unit, Libtmux.Error.t) result
  (** Start the supplied command in the existing pane. A running process causes
      failure unless [kill_running:true] explicitly replaces it. The pane ID
      remains unchanged. *)

  val clear_history : t -> Libtmux.Pane.target -> (unit, Libtmux.Error.t) result
  (** Clear stored scrollback for this pane. The visible screen and running
      process remain; later captures cannot recover discarded history. *)

  val program_state :
    t -> Libtmux.Pane.target -> (Libtmux.Program.state, Libtmux.Error.t) result
  (** Read whether the pane's program still runs or how it ended. tmux removes a
      pane whose program ends unless its [remain-on-exit] option keeps it, so an
      exit is reported only for a retained pane; a removed pane fails with
      {!Libtmux.Error.No_such_entity}. Needs tmux 3.7 or newer, as the backends'
      [Program] modules do: the result on an older daemon is
      {!Libtmux.Error.Unsupported_version}. *)

  (* END GENERATED OPERATIONS *)

  val close : t -> (unit, Libtmux.Error.t) result
  (** Retire the generation and close owned control clients and descriptors.
      Reject new {!submit} and {!subscribe} calls as soon as closing starts, and
      withdraw the commands tmux was not yet sent. Then wait while the
      {!Program} calls that are starting or ending a program, or were cancelled,
      end their program, however many there are. The close goes on when none of
      them gets further for the longest grace given to a {!Program} call in
      progress and eight of the client's [timeout]s: no exchange with tmux and
      no call has ended in that time. A call it gave up on can no longer reach
      tmux: its pane stays, and its program too if it still ran. A close by the
      function of {!Program.with_}, or by any fiber that function forked, does
      not wait for that call. Concurrent calls await the same teardown result.
      Later calls retain a teardown failure instead of treating the closed flag
      as success. Each helper gets 200 ms of TERM grace, followed by KILL if
      needed and reaping. Other fibers can run during that wait. The grace is
      per helper; it does not bound scheduling, filesystem or uninterruptible
      kernel work. No signal targets the daemon. tmux's [exit-unattached] and
      [exit-empty] policies can end the daemon after its clients or sessions
      disappear. *)
end

(** Programs a client starts and owns to the end: start one from an executable
    and literal arguments, wait for its exit status or signal, read its final
    screen, stop it and remove what the start created.

    A program needs tmux 3.7 or newer. On an older daemon {!Program.start} and
    {!Program.with_} return {!Libtmux.Error.Unsupported_version} and create
    nothing.

    A program runs in a new detached window of a session the caller chose. That
    window's one pane belongs to the program; the session and everything else in
    it stay the caller's, and {!Program.stop} and {!Program.with_} remove that
    pane and nothing else. Send the program input and read its output with the
    {!Client} functions that take {!Program.pane}.

    The program's standard output and standard error both reach the pane's
    terminal, so the screen shows them merged and rendered, not as the bytes
    written. The end of that output can be missing from the screen when the
    program exits right after writing it: tmux closes the terminal when it
    collects the program. This happens on every tmux release it was measured on,
    3.7 through 3.8; before 3.7 a large output often loses its end, which is why
    an older daemon is refused. A program whose last output matters stays until
    that output is on the screen. The exit status and signal are exact. They are
    those of the process tmux started: a program that leaves a child behind is
    finished when that first process is.

    {[
    let open Libtmux_eio in
    Program.with_ client ~session ~program:"/bin/sh" [ "-c"; "exit 3" ]
      (fun p ->
        match Program.wait p with
        | Ok exit -> exit
        | Error error -> failwith (Format.asprintf "%a" Libtmux.Error.pp error))
    ]}

    Another client can respawn the program's pane, and the pane then belongs to
    the process it started. {!Program.wait}, {!Program.screen}, {!Program.stop}
    and {!Program.with_} return {!Libtmux.Error.Respawned}: they do not report
    that process's exit or screen, signal it or remove its pane. They know it by
    the process ID and the start command the pane reports, and tmux 3.8 reports
    no process ID once the pane's terminal is closed. There, a process that has
    ended or closed its terminal is taken for the program when it was started
    with the program's own command, as [respawn-pane] without a command does, or
    when that command is over 16 KiB. A pane that [respawn-pane -E] emptied is
    taken for the program's too. The exit is then the hangup that ended the
    program, but the screen can show another client's text. On tmux 3.8, if a
    replacement starts between the pre-removal state check and the daemon's
    removal job and already ended with an empty [pane_pid], the removal guard
    evaluates to [0] and removes that replacement pane.

    Cancelling {!Program.start}, {!Program.stop} or {!Program.with_} ends the
    program and removes its pane before the cancellation is raised. A
    {!Program.start} whose window tmux was not yet asked for only ends. The
    cleanup takes no command slot and goes ahead of the client's queue, behind
    one command already under way and the cleanup of other cancelled calls. For
    {!Program.start} and {!Program.stop} it is at most fourteen of the client's
    [timeout]s. For {!Program.with_} it is at most the program's grace and
    sixteen [timeout]s. Eight of them are for the daemon to remove the pane, and
    start again whenever the pane of another call goes. A reply tmux cut short
    is asked for again, twice at most.

    When the client's switch ends or another fiber closes it, the client stays
    open for this cleanup, for the time {!Client.close} names. A
    {!Program.start} still in progress at that moment, also that of
    {!Program.with_}, ends its program too. *)
module Program : sig
  type t
  (** One started program and the pane it runs in. The handle belongs to the
      domain of the client that started it. It holds a file descriptor for the
      program until the exit is known, {!stop} returns or the client closes. *)

  val start :
    ?cwd:string ->
    ?environment:(string * string) list ->
    Client.t ->
    session:Libtmux.Session.target ->
    program:string ->
    string list ->
    (t, Libtmux.Error.t) result
  (** Start [program] with these arguments in a new detached window of
      [session]. tmux executes the program itself and no shell reads its name or
      an argument: a space, a [$], an empty argument and a trailing [;] arrive
      unchanged. A name without a slash is looked up in [PATH]: that of
      [environment] if it sets one, else the session's or the daemon's. [cwd],
      [environment] and a program with no arguments follow
      {!Libtmux.Spawn.make}.

      tmux does not report a program it could not execute, so a missing
      executable is not an error here: {!wait} returns [Exited 1] when arguments
      were given and, for a program alone, [Exited 127] when it is missing and
      [Exited 126] when it may not be executed.

      The pane is created first and told to keep its exit, and only then is the
      program started in it, so a program that exits at once is still observed.
      A program that {!start} returned is the caller's to {!stop}: it runs on
      when the client closes. An invalid program, directory or environment, or a
      NUL byte in an argument, returns {!Libtmux.Error.Invalid_input}. More than
      4096 arguments, more than 256 environment entries or a command over 1 MiB
      returns {!Libtmux.Error.Capacity}, and a daemon older than tmux 3.7
      returns {!Libtmux.Error.Unsupported_version}. None of these creates a
      window. tmux can take longer than the client's [timeout] to read a command
      near those limits, and a timeout closes the client: connect with a longer
      one for such a program.

      A later failure removes the window before it returns, unless its pane was
      respawned. A failure that closes the client cannot remove it, such as the
      {!Libtmux.Error.Outcome_unknown} a failing hook of the daemon gives. What
      stays then depends on the step, and the error does not name it:

      - Until tmux is told to keep the pane's exit, the window closes by itself
        after eight exchange timeouts, rounded up to a second, where the daemon
        finds [sleep] and [remain-on-exit] does not keep new windows.
      - After that and before the program starts, the window stays with a dead
        pane.
      - Once the program has started it runs on, and its pane stays after it
        ends.

      Cancelling the calling fiber kills the program if tmux has started it, and
      removes the window, as the module description says. So does a client that
      starts to close before {!start} returns: the result is
      {!Libtmux.Error.Closed}. *)

  val pane : t -> Libtmux.Pane.target
  (** The program's pane, without I/O. It stays valid until {!stop}. *)

  val window : t -> Libtmux.Window.target
  (** The window {!start} created for the program, without I/O. *)

  val wait :
    ?timeout:float -> t -> (Libtmux.Program.exit, Libtmux.Error.t) result
  (** Wait until the program has ended, then return how. The wait follows the
      program's process, reads the exit from tmux and lets tmux close the
      terminal, which shows that it has read all output. A child the program
      left behind can hold the terminal open while it writes: the exit is then
      returned after a quarter of a second, or at [timeout] if that is sooner,
      and the screen can still change. So can a [pipe-pane] command that has
      output to read: the exit is then returned when it has read that, or at
      [timeout]. [timeout] defaults to one second; when it passes before tmux
      reports an exit the result is {!Libtmux.Error.Deadline_exceeded} and the
      program keeps running, so wait again or {!stop} it. Cancelling the calling
      fiber raises Eio's cancellation and leaves the program as it is. A known
      exit is returned again without I/O, including after {!stop}. A pane that
      something else removed has no exit to read: the result is
      {!Libtmux.Error.No_such_entity}, and {!Libtmux.Error.Respawned} for a pane
      that was respawned. *)

  val screen :
    ?scratch_dir:string ->
    t ->
    (Libtmux.Captured_text.t, Libtmux.Error.t) result
  (** Read the visible rows of the program's pane as {!Client.capture_text}
      does: after {!wait}, the final screen, which can lack the end of the
      program's output as the module description says. tmux drops escape
      sequences, trims trailing spaces on each row, applies carriage returns,
      splits soft-wrapped lines into one row per screen row, replaces invalid
      UTF-8 bytes with U+FFFD in UTF-8 control mode, and captures whichever
      screen (normal or alternate) is active at the pane's current window size.
      Rows that scrolled off the screen are not included, and the rows are
      bounded as that function's are. After {!stop} the pane is gone and the
      result is {!Libtmux.Error.Closed}. *)

  val stop : ?grace:float -> t -> (Libtmux.Program.exit, Libtmux.Error.t) result
  (** End the program if it still runs, then remove its pane. A running program
      is sent TERM and, when it has not ended after [grace] seconds (default
      0.2), KILL; the result is how it ended: a {!Libtmux.Program.Signaled}
      exit, or the [Exited] status of a program that handles TERM and exits.
      Only the process tmux started is signalled; removing the pane then hangs
      up whatever still holds its terminal, and cuts off what a [pipe-pane]
      command did not read within [grace]. A pane that was respawned stays: the
      program is ended if it outlived its terminal, and the result is
      {!Libtmux.Error.Respawned}, also when {!wait} knows the program's exit.
      The program is killed if it still runs, and the pane removed, even when
      the exit could not be read, and that failure is the result. A stopped
      program returns its known exit again; when removal itself failed, call
      {!stop} again. Besides the commands queued ahead of it, {!stop} takes at
      most [grace] and eighteen of the client's [timeout]s. Eight of them are
      for the daemon to remove the pane, and start again whenever the pane of
      another call goes. Cancelling the calling fiber ends the grace: the
      program is killed and its pane removed, as the module description says. *)

  val with_ :
    ?cwd:string ->
    ?environment:(string * string) list ->
    ?grace:float ->
    Client.t ->
    session:Libtmux.Session.target ->
    program:string ->
    string list ->
    (t -> 'a) ->
    ('a, Libtmux.Error.t) result
  (** {!start} a program, run [f] on it, then end the program and remove its
      pane as {!stop} does, on every exit of [f], including an exception or Eio
      cancellation. An exception from [f] propagates after that cleanup, and a
      cleanup failure never replaces it. When [f] returns, a cleanup failure is
      the result. [f] does not run when the client started to close before it:
      the result is {!Libtmux.Error.Closed}. The cleanup needs the client: if
      that closed while [f] still ran and was not cancelled, if [f] or a failed
      exchange closed it, or if a close gave up on the cleanup, the program runs
      on and its pane stays. *)
end

(** Apply workspace plans through Eio while retaining journals across caller
    cancellation. Handles belong to the creating domain; the application owns
    the scheduler and switch. *)
module Workspace : sig
  type t

  val submit :
    Client.t -> Libtmux_workspace.Plan.t -> (t, Libtmux.Error.t) result
  (** Allocate a generation-bound handle without I/O. The supplied client is
      borrowed; closing the handle leaves it open. *)

  val submit_bootstrap :
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?config_file:string ->
    ?timeout:float ->
    sw:Eio.Switch.t ->
    process_mgr:_ Eio.Process.mgr ->
    mono_clock:_ Eio.Time.Mono.t ->
    Libtmux_workspace.Plan.t ->
    (t, Libtmux.Error.t) result
  (** Allocate a missing-endpoint execution without I/O. Await starts control
      new-session and binds that same connection. The handle owns its new client
      within [sw]; it never owns the daemon. [config_file] is passed to tmux as
      [-f] when the new-session command starts the server, so it replaces the
      default configuration files; a daemon already listening on the endpoint
      has read its own configuration and ignores it. *)

  val await :
    ?compensate_on_failure:bool ->
    t ->
    (Libtmux_workspace.Execution.receipt, Libtmux.Error.t) result
  (** Apply steps at most once per execution handle. Expected failures return a
      retained journal. On initial application, [compensate_on_failure] defaults
      to [true], attempting removal of proven newly created panes after failure
      or cancellation. Passing [false] skips that compensation. Eio cancellation
      propagates after progress is recorded and at most 500 ms of protected
      compensation. Admitted commands can still complete under client ownership;
      use {!inspect} before manual recovery. *)

  val inspect :
    t -> (Libtmux_workspace.Execution.receipt, Libtmux.Error.t) result
  (** Copy the retained {!type:Libtmux_workspace.Execution.receipt} without I/O,
      on the owning domain, including after execution or client closure. Pending
      steps can settle as the client progresses; earlier receipts keep their own
      step and cleanup arrays. *)

  val client : t -> Client.t option
  (** Borrow the existing or bootstrapped {!Client.t} without I/O for subsequent
      actions or recovery. {!close} releases a client owned by this workspace
      execution handle. *)

  val close : t -> (unit, Libtmux.Error.t) result
  (** Release an owned client through {!Client.close}. Active await returns
      Busy. Closing is idempotent; completed journals remain readable. *)
end

val with_private_daemon :
  ?cleanup:Cleanup.t ->
  ?binary:string ->
  ?config_file:string ->
  ?root:string ->
  ?session:string ->
  ?timeout:float ->
  process_mgr:_ Eio.Process.mgr ->
  mono_clock:_ Eio.Time.Mono.t ->
  (Libtmux.Endpoint.t -> 'a) ->
  ('a, Libtmux.Error.t) result
(** Run [f] against a tmux daemon this call starts and owns, then stop it. The
    daemon listens on a socket in a fresh directory, created mode [0700] under
    [root] (default: the system temporary directory) and named with the prefix
    [libtmux-ocaml-]. It reads [config_file], or nothing when none is given,
    instead of any default configuration. Neither [TMUX] nor [TMUX_PANE] reaches
    it. A [root] whose socket path would exceed the 107 bytes of a Unix socket
    address returns {!Libtmux.Error.Invalid_input} before anything is created.

    [f] receives the {!Libtmux.Endpoint.t} once the socket answers, within
    [timeout] seconds (default 5). The daemon stays alive until it is stopped,
    even with no session. {!Client.connect} needs a session to attach to, so
    pass [session] to start the daemon with one detached session of that name,
    with a single window named [main] running [/bin/cat -u], or create the first
    session with {!Workspace.submit_bootstrap}. Close every client made for
    [endpoint] before [f] returns.

    On every exit of [f], including an exception or Eio cancellation, the daemon
    is terminated and reaped, the call checks that nothing answers the socket,
    and the directory is removed. An exception from [f] propagates after
    cleanup, and a cleanup failure never replaces it; failures are retained in
    [cleanup]. When [f] returns, a cleanup failure is the result. A daemon that
    still answers, or one that cannot be reaped, leaves the directory in place
    and returns {!Libtmux.Error.Filesystem} or the cleanup error with its path.
    Normal return gives [Ok] of the value of [f]. The helper runs [f] in its own
    switch. The daemon's child process and cleanup are not cancellable:
    cancellation of the calling fiber waits for the daemon's termination before
    it propagates. *)
