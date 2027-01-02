(** Blocking Linux tmux clients with explicit scoped cancellation.

    Client methods perform I/O unless documented otherwise. Captured
    {!Libtmux.Snapshot} observations and retained {!Operation.inspect} remain
    local. Clients belong to the connecting domain. Closure releases their owned
    resources; tmux applies its configured daemon lifetime.

    See {!Client} for acquisition and commands, {!Operation} for cancellation
    outcomes, {!Subscription} for bounded future output, and {!Program} for a
    program the caller starts and owns until it exits.
    {!val-with_private_daemon} starts a daemon the caller owns for one scope.
    The
    {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/control.md}control
     guide} explains binding, completion and recovery. *)

(** Retained failures from releasing processes and descriptors. Reports belong
    to their creating domain and remain readable after client closure. They
    preserve secondary failures without replacing a primary exception or
    cancellation. *)
module Cleanup : sig
  type t = Cleanup.t

  type phase = Cleanup.phase =
    | Close_pipe
    | Open_pidfd
    | Close_pidfd
    | Terminate
    | Grace
    | Kill
    | Reap
    | Unreaped_child
    | Cancel_workers
    | Release_hook
    | Notify_waiters
    | Remove_directory

  type issue = Cleanup.issue = {
    phase : phase;
    error : Libtmux.Error.t option;
    exception_ : exn;
    backtrace : Printexc.raw_backtrace;
  }
  (** One failed cleanup action. [error] retains a typed library cause when
      available; [exception_] and [backtrace] retain the original exception.
      [Unreaped_child] means exit was not established after a failed signal. It
      does not release ownership or authorize signalling a reused PID. *)

  type snapshot = Cleanup.snapshot = { issues : issue Iarray.t; omitted : int }
  (** Issues in occurrence order, with a count of additional omitted issues. A
      report retains at most 64 entries. This bounds entry count, not heap
      retention: exception payloads and backtraces may retain other values.
      These diagnostics are not immutable graph observations. *)

  val create : unit -> t
  (** Create an empty report without I/O. Supply it before {!Client.connect},
      {!Workspace.submit_bootstrap} or {!Terminal.attach_current} to retain
      cleanup evidence even when setup fails or cancellation raises. *)

  val inspect : t -> (snapshot, Libtmux.Error.t) result
  (** Copy the current diagnostics without I/O. Returns
      {!Libtmux.Error.Wrong_domain} outside the creating domain. *)
end

module Rendered = Libtmux.Captured_text
(** Blocking native Linux transport. No Eio scheduler is started. *)

module Cancellation : sig
  type t

  exception Cancelled

  val with_ : (t -> 'a) -> 'a
  (** Own a cancellation token for the callback's lifetime. Leaving the scope
      cancels outstanding waiters and releases its descriptors after they
      finish. An escaped token is cancelled and cannot be reused. *)

  val cancel : t -> unit
  (** Wake waiters. Safe from another domain or systhread, but not from a signal
      handler. Repeated calls and calls after scope exit have no effect. *)
end

(** Interactive attachment using borrowed application streams. This utility
    addresses the current daemon explicitly and does not reuse captured targets.
*)
module Terminal : sig
  val attach_current :
    ?cancel:Cancellation.t ->
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?read_only:bool ->
    ?update_environment:bool ->
    ?stdin:Unix.file_descr ->
    ?stdout:Unix.file_descr ->
    ?stderr:Unix.file_descr ->
    Libtmux.Endpoint.t ->
    session:Libtmux.Session.Id.t ->
    (unit, Libtmux.Error.t) result
  (** Run an interactive terminal client until it exits. Select the exact
      session ID on the daemon currently listening at [endpoint]; this is
      explicitly unbound and accepts no captured target. No retry or daemon
      startup occurs. A successful result proves client exit, not continued
      attachment. Diagnostics go to [stderr].

      Descriptors default to the application's standard streams and remain
      caller-owned. [stdin] must be a terminal. Environment updates and
      read-only mode are disabled by default; inherited [TMUX] and [TMUX_PANE]
      are removed. Cancellation terminates and reaps this terminal client,
      leaves the daemon running, then raises {!Cancellation.Cancelled}. TERM
      gets 200 ms of cooperative grace before KILL and reaping. Scheduling and
      uninterruptible kernel work can add time. Supply [cleanup] before the call
      to retain secondary failures after cancellation. *)
end

(** Retained outcomes remain inspectable after client closure, on the owning
    domain. Keep the handle from {!Client.submit} before {!Client.await}, then
    read {!Operation.inspect}. The
    {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/hook-recovery.md}hook
     recovery walkthrough} shows creation evidence after a later hook failure.
*)
module Operation : sig
  type 'a t

  type cleanup_receipt = {
    cause : Libtmux.Error.t;
    owned_buffers : string list;
    created : Libtmux.Created.t list;
  }
  (** [created] retains IDs reported before a later hook or completion failure.
      It does not prove those resources still exist or authorize retry. *)

  type 'a state =
    | Queued
    | Not_started
    | Written
    | Acknowledged
    | Finished of ('a, Libtmux.Error.t) result
    | Outcome_unknown of cleanup_receipt

  val id : 'a t -> string

  val inspect : 'a t -> ('a state, Libtmux.Error.t) result
  (** No I/O. Results remain inspectable after client closure, on the owning
      domain. *)

  val cancel : 'a t -> (unit, Libtmux.Error.t) result
  (** Remove queued work before it is written. Admitted commands retain their
      owner and are drained by {!Client.await}; cancellation does not undo
      effects. Returns [Busy] while another blocking caller owns the client; use
      a {!Cancellation.t} token to interrupt that caller. *)
end

(** Bounded future-byte observation with Data/Gap/End and local cursors. Polling
    is local; waiting and admission belong to the backend. *)
module Subscription : sig
  type t

  val poll : t -> (Libtmux.Output.event option, Libtmux.Error.t) result
  (** Remove a queued event without I/O. Owning domain only, including after
      client closure. [None] means no queued event, not proof of continuity. *)

  val next :
    ?cancel:Cancellation.t ->
    ?timeout:float ->
    t ->
    (Libtmux.Output.event option, Libtmux.Error.t) result
  (** Pump all subscription lanes until one event is available. Default deadline
      is one second. [None] follows a consumed End. A deadline keeps the
      subscription active; cancellation closes it and raises Cancelled. *)

  val close : t -> (unit, Libtmux.Error.t) result
  (** End an active subscription with Cancelled and discard pending data.
      Preserve an already ended subscription's terminal reason. Release and reap
      an unused lane; later calls retain cleanup failures. Does not stop the
      daemon. {!poll} can still read the terminal event. *)

  val wait_for_bytes :
    ?cancel:Cancellation.t ->
    ?timeout:float ->
    t ->
    text:string ->
    (Libtmux.Output.cursor, Libtmux.Output.wait_error) result
  (** Consume future bytes until the nonempty pattern matches, including across
      Data boundaries. Maximum pattern: 64 KiB. Return the cursor at the match's
      end within its consumed event. Gaps stop matching; no rendered or earlier
      output is searched. Timeout leaves the subscription active. *)
end

(** An explicit generation-bound connection. Applications retain ownership of
    the endpoint choice and resource lifetime.

    {1 What is on here}

    A client does a great many things, so this module has a great many
    functions. They fall into a few groups:

    {b Connecting and closing.} {!Client.connect} attaches to a daemon that is
    already running, given a {!Libtmux.Endpoint.t}; the daemon needs at least
    one session and must share the caller's PID namespace and filesystem.
    {!Client.close} releases the control clients and descriptors the client owns
    and sends no signal to the daemon. {!Client.source} and {!Client.version}
    read what the client is bound to without I/O, and {!Client.cleanup} returns
    the {!Cleanup.t} report that retains failed releases.

    {!Client.connect}, {!Client.close}, {!Client.source}, {!Client.version} and
    {!Client.cleanup}

    {b Listing everything.} {!Client.capture} lists sessions, windows, window
    links, panes and clients with a fixed number of listing commands and returns
    a {!Libtmux.Snapshot}. The listings span an interval rather than one
    instant, and a race between them fails validation. Reading the snapshot,
    even after {!Client.close}, performs no I/O: filter its collections with
    {!Libtmux.Expr} and {!Libtmux.Query.matching}, or look an entity up with
    {!Libtmux.Snapshot.find_pane}.

    {!Client.capture}, {!Libtmux.Snapshot}, {!Libtmux.Expr},
    {!Libtmux.Query.matching} and {!Libtmux.Snapshot.find_pane}

    {b Reading a pane.} {!Client.capture_text} returns the rendered rows of a
    pane's ordinary screen, from [start] to [end_] inclusive, as a
    {!Libtmux.Captured_text}; it works through a private file in a scratch
    directory the daemon can also read. {!Client.wait_for_text} captures again
    after output until the screen contains the text or the deadline passes.
    {!Client.subscribe} returns a {!Subscription.t} of the bytes the pane prints
    once it is admitted, read with {!Subscription.next}; overflow and layout or
    membership changes end it with an explicit gap. {!Client.program_state}
    reports whether a pane's program still runs or how it ended, which tmux
    keeps only for a pane that {!Program} started or [remain-on-exit] retained.
    It needs tmux 3.7 or newer.

    {!Client.capture_text}, {!Client.wait_for_text}, {!Client.subscribe},
    {!Client.program_state} and {!Subscription.next}

    {b Sending input and synchronizing.} {!Client.send_text} writes literal
    bytes to a pane and {!Client.send_keys} sends a list of {!Libtmux.Key.t} in
    order; neither adds an Enter. {!Client.wait_for} waits on a named tmux
    semaphore using a dedicated lane, and {!Client.signal} releases a waiter or
    keeps the signal for a later wait. {!Client.signal} does not signal an OS
    process.

    {!Client.send_text}, {!Client.send_keys}, {!Client.wait_for} and
    {!Client.signal}

    {b Creating things.} {!Client.create_session} creates a detached session and
    fails on a name collision. {!Client.create_window} adds a detached window to
    a session and rejects an occupied explicit index, and {!Client.split_pane}
    adds a detached pane beside a target. {!Client.break_pane} moves an existing
    pane into a new window at an explicit index. Each returns a
    {!Libtmux.Created.t} with the IDs tmux reports.

    {!Client.create_session}, {!Client.create_window}, {!Client.split_pane} and
    {!Client.break_pane}

    {b Changing things.} A function ending in [_at] addresses the window at an
    index, or the client bearing a name, as it is when the command runs rather
    than when a snapshot was captured. {!Client.kill_window} destroys the
    window, all its session links and every pane in it, while
    {!Client.unlink_window_at} removes one link and tmux rejects removing a
    window's last link unless [allow_kill] is true. {!Client.kill_server} stops
    the daemon and closes this client. Resize and layout functions request a
    geometry: tmux can constrain the result, so capture again to observe it.

    - Sessions: {!Client.rename_session} and {!Client.kill_session}
    - Server: {!Client.kill_server}
    - Windows: {!Client.rename_window}, {!Client.select_window_at},
      {!Client.link_window}, {!Client.unlink_window_at},
      {!Client.move_window_at}, {!Client.resize_window},
      {!Client.select_layout}, {!Client.cycle_layout} and {!Client.kill_window}
    - Panes: {!Client.select_pane}, {!Client.set_pane_title},
      {!Client.resize_pane}, {!Client.move_pane}, {!Client.swap_panes},
      {!Client.rotate_panes}, {!Client.zoom_pane}, {!Client.respawn_pane},
      {!Client.clear_history} and {!Client.kill_pane}
    - Clients: {!Client.switch_client_at}, {!Client.request_detach_client_at},
      {!Client.refresh_client_at} and {!Client.resize_control_client_at}

    {b Options, hooks and environment.} Every option and hook function takes a
    {!Libtmux.Options.type-scope}, so one function serves the server, the global
    session and window tables, and a session, window or pane.
    {!Client.capture_options}, {!Client.capture_hooks} and
    {!Client.capture_environment} return a whole table, while
    {!Client.read_option} and {!Client.read_hook} read one exact name and return
    [None] when there is no entry. Option text is literal, with tmux format
    expansion disabled, and {!Client.set_hook} encodes {!Libtmux.Hook.command}
    values as command data, not shell code. {!Client.unset_environment} removes
    the local entry so a global value applies again, while
    {!Client.remove_environment} stores a removal marker that excludes the
    variable from future panes.

    - Options: {!Client.capture_options}, {!Client.read_option},
      {!Client.set_option}, {!Client.unset_option} and
      {!Client.clear_option_array}
    - Hooks: {!Client.capture_hooks}, {!Client.read_hook}, {!Client.set_hook},
      {!Client.remove_hook} and {!Client.run_hook}
    - Environment: {!Client.capture_environment}, {!Client.set_environment},
      {!Client.unset_environment} and {!Client.remove_environment}

    {b Running a command.} {!Client.submit} validates a {!Libtmux.Command.t} and
    reserves queue capacity without I/O, returning an {!Operation.t}.
    {!Client.await} pumps admitted work until that operation finishes; only one
    blocking caller may own the client at a time. {!Client.run} does both in one
    call, as most functions above do for the command {!Libtmux.Operations}
    builds. Keep the handle from {!Client.submit} to read {!Operation.inspect}
    after a failure or cancellation.

    {!Client.submit}, {!Client.await} and {!Client.run} *)
module Client : sig
  type t

  val connect :
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?timeout:float ->
    Libtmux.Endpoint.t ->
    (t, Libtmux.Error.t) result
  (** Attach to an existing local daemon with at least one session. Pass
      {!Libtmux.Endpoint.from_env} [()] for default server selection or
      {!Libtmux.Endpoint.socket_path} / {!Libtmux.Endpoint.named_socket} for an
      explicit socket. The caller and daemon must share the PID namespace and
      filesystem. A local socket pathname alone does not establish these
      preconditions. [timeout] is the maximum seconds per control exchange,
      defaulting to one second. Requires Linux pidfd support. The client belongs
      to the current domain. Initial and auxiliary attachments suppress tmux's
      [update-environment] behavior. *)

  val cleanup : t -> Cleanup.t
  (** Read the report supplied at connection time, or its fresh default.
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
  (** Acquire verified coverage of the pane's observed session/window. Choose
      the least session ID unless explicitly supplied. Reuse one lane per
      session. Defaults: 1 MiB and 1024 queued events per subscriber; at most 16
      subscribers and eight client lanes including commands. Reserve payload
      against the shared 32 MiB budget before admission.

      Queue capacities remain reserved while empty. Captures and reads need
      additional scratch space; their admission can return
      {!Libtmux.Error.Capacity} below the subscriber-count limit. See the
      {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/streaming.md#plan-shared-capacity}shared
       capacity guide} for the combined reservations and process slots.

      Data starts after admission's marker. Layout/membership changes end
      continuity conservatively. Overflow emits Gap then End, without blocking
      another subscriber. Blocking delivery advances during Subscription.next.
      There is no snapshot/history barrier or automatic recovery. *)

  val wait_for_text :
    ?cancel:Cancellation.t ->
    ?timeout:float ->
    ?scratch_dir:string ->
    t ->
    Libtmux.Pane.t ->
    text:string ->
    (Rendered.t, Libtmux.Error.t) result
  (** Subscribe, capture the ordinary screen immediately, and recapture after
      output. Membership/overflow gaps trigger explicit fresh capture and new
      coverage in the same binding. Maximum pattern: 64 KiB. Success returns a
      capture that contains the text. Transient text between captures may be
      missed. Check the deadline between bounded acquisitions; in-flight I/O
      retains the client's exchange timeout. Release the temporary subscription
      without replacing an earlier error or cancellation; inspect {!cleanup} for
      secondary failures. Otherwise cleanup failure prevents success or renewed
      coverage. No capture/stream barrier exists. *)

  val submit :
    t -> 'a Libtmux.Command.t -> ('a Operation.t, Libtmux.Error.t) result
  (** Validate and reserve queue capacity without I/O. *)

  val await :
    ?cancel:Cancellation.t -> 'a Operation.t -> ('a, Libtmux.Error.t) result
  (** Pump admitted work until this operation is finished. Only one blocking
      caller may own the client at a time. Cancellation removes queued work or
      drains admitted work before raising [Cancellation.Cancelled]. The handle
      retains its outcome. Draining has at most one exchange timeout from
      detection; local scratch filesystem I/O and owned-child cleanup must also
      finish. Each owned child gets 200 ms of TERM grace before forced
      termination and reaping; scheduling and kernel completion can add time. No
      background scheduler or worker is started. *)

  val run :
    ?cancel:Cancellation.t ->
    t ->
    'a Libtmux.Command.t ->
    ('a, Libtmux.Error.t) result
  (** Submit and await. Use the two calls separately to retain an operation
      handle. *)

  val capture :
    ?cancel:Cancellation.t -> t -> (Libtmux.Snapshot.t, Libtmux.Error.t) result
  (** Acquire a complete graph over a recorded interval, with a fixed number of
      listing commands. Races fail validation. Access to returned values
      performs no I/O, including after closing the client. *)

  val capture_text :
    ?cancel:Cancellation.t ->
    ?scratch_dir:string ->
    t ->
    Libtmux.Pane.t ->
    start:int ->
    end_:int ->
    (Rendered.t, Libtmux.Error.t) result
  (** Capture ordinary rendered screen rows, inclusively, via an owned paste
      buffer and private file. Reject applicable capture/save hooks. The scratch
      directory defaults to [/tmp] and must be local storage shared with the
      daemon. Pending and alternate-screen byte modes are unsupported. This
      observes an interval and establishes no stream continuity barrier. *)

  (* BEGIN GENERATED OPERATIONS *)
  val rename_window :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    name:string ->
    (unit, Libtmux.Error.t) result
  (** Set the global window name. Every session link observes the new name on
      its next capture; existing snapshots retain the old value. *)

  val rename_session :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Session.target ->
    name:string ->
    (unit, Libtmux.Error.t) result
  (** Set the session name, rejecting a conflicting existing name. Bound IDs
      remain usable; existing snapshots retain their captured names. *)

  val switch_client_at :
    ?cancel:Cancellation.t ->
    ?update_environment:bool ->
    t ->
    Libtmux.Client_name.t ->
    session:Libtmux.Session.target ->
    (unit, Libtmux.Error.t) result
  (** Switch the client currently bearing this name to the bound session.
      Environment updates are disabled by default. This can move either a
      terminal client or a control client; it does not open a new terminal. *)

  val request_detach_client_at :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Client_name.t ->
    (unit, Libtmux.Error.t) result
  (** Request detachment of the client currently bearing this name. Success
      confirms request processing, not peer exit. Detaching the library's own
      primary lane can lose the response and retire its generation. *)

  val refresh_client_at :
    ?cancel:Cancellation.t ->
    ?status_only:bool ->
    t ->
    Libtmux.Client_name.t ->
    (unit, Libtmux.Error.t) result
  (** Request a redraw; no terminal-rendering completion is implied. *)

  val resize_control_client_at :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Client_name.t ->
    width:int ->
    height:int ->
    (unit, Libtmux.Error.t) result
  (** Set a control client's reported size. tmux rejects terminal clients. *)

  val send_text :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    text:string ->
    (unit, Libtmux.Error.t) result
  (** Literal bytes, without an implicit Enter. NUL is rejected at admission. *)

  val send_keys :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    Libtmux.Key.t list ->
    (unit, Libtmux.Error.t) result
  (** Send named tmux keys in order, without an implicit Enter. Use {!send_text}
      for literal bytes rather than key interpretation. *)

  val wait_for :
    ?cancel:Cancellation.t -> t -> string -> (unit, Libtmux.Error.t) result
  (** Wait on a named tmux semaphore using a dedicated bound lane. *)

  val signal :
    ?cancel:Cancellation.t -> t -> string -> (unit, Libtmux.Error.t) result
  (** Signal a named tmux semaphore, releasing a waiter or retaining the signal
      for a later {!wait_for}. This does not signal an OS process. *)

  val capture_environment :
    ?cancel:Cancellation.t ->
    ?hidden:bool ->
    t ->
    Libtmux.Environment.scope ->
    (Libtmux.Environment.t, Libtmux.Error.t) result
  (** Acquire a bounded table through a read-only command process. Its response
      must identify the bound daemon while the original pidfd remains live.
      Unsupported external variable names fail decoding; they are not omitted.
  *)

  val set_environment :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Environment.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Remove the local entry, allowing a global value to apply to future panes.
  *)

  val remove_environment :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Environment.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Store a removal marker, excluding the variable from future panes. *)

  val capture_options :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    ?index:int ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Remove a local override or one array element. Global built-ins reset to
      their tmux defaults; this does not recursively unset child overrides. *)

  val clear_option_array :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Set a local empty array, masking inheritance. *)

  val capture_hooks :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Options.scope ->
    (Libtmux.Options.t, Libtmux.Error.t) result
  (** Capture locally configured built-in hooks. Command values are tmux's
      printed representation, retained as data. *)

  val read_hook :
    ?cancel:Cancellation.t ->
    ?include_inherited:bool ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (Libtmux.Options.value option, Libtmux.Error.t) result
  (** Read an exact hook name. Inheritance is included by default; [None] means
      no entry under the selected policy. Missing targets remain errors. *)

  val set_hook :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    ?index:int ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Remove the local hook or one indexed array entry. An inherited hook may
      become effective again; this does not stop work it already started. *)

  val run_hook :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Options.scope ->
    string ->
    (unit, Libtmux.Error.t) result
  (** Run the effective hook in an explicit session, window or pane context. A
      successful result follows completion of its synchronous command queue.
      Background work started by a hook has its own lifetime. A later hook
      failure returns an uncertain outcome; preceding effects remain. Named [@]
      hooks return [Unsupported] because tmux can hide their parse failures in
      the server log. Configuration and inspection remain available. *)

  val create_session :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    ?index:int ->
    ?name:string ->
    ?spawn:Libtmux.Spawn.t ->
    t ->
    Libtmux.Session.target ->
    (Libtmux.Created.t, Libtmux.Error.t) result
  (** Create detached, rejecting an occupied explicit index. *)

  val split_pane :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Session.target ->
    (unit, Libtmux.Error.t) result
  (** Remove the session and its window links. Windows with no other links and
      their panes are destroyed. Removing the last session may stop tmux. *)

  val kill_window :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    (unit, Libtmux.Error.t) result
  (** Destroy the window, all its session links and every contained pane. This
      acts on the global window, not a single contextual link. *)

  val kill_pane :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Destroy the target pane and its running process. tmux removes a window
      that becomes empty and may remove its now-empty sessions. *)

  val kill_server :
    ?cancel:Cancellation.t -> t -> (unit, Libtmux.Error.t) result
  (** Stop the whole tmux server: destroy every session and window and close
      every client. The command has no reply. A backend reports success when the
      daemon it is bound to has exited, then retires its own connection; other
      clients of that daemon see it disconnect. *)

  val select_window_at :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Operate on the session's current index at execution, not an old link
      incarnation. *)

  val unlink_window_at :
    ?cancel:Cancellation.t ->
    ?allow_kill:bool ->
    t ->
    Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Without [allow_kill], tmux rejects removal of the last link to a window.
  *)

  val link_window :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    session:Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Add a session-specific link to the global window at [index], rejecting an
      occupied index. The source window and its panes stay shared. *)

  val move_window_at :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Session.target ->
    from_index:int ->
    session:Libtmux.Session.target ->
    index:int ->
    (unit, Libtmux.Error.t) result
  (** Move the source session's current link at [from_index]. Destination
      collisions fail. *)

  val select_pane :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Make the pane active in its containing window. This does not open or
      attach a terminal client. *)

  val set_pane_title :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    title:string ->
    (unit, Libtmux.Error.t) result
  (** Set the pane title as literal text, without tmux format expansion. A
      running terminal application can subsequently replace the title. *)

  val resize_pane :
    ?cancel:Cancellation.t ->
    ?width:int ->
    ?height:int ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. tmux can constrain the result to the
      available layout. Capture again to observe the actual dimensions. *)

  val resize_window :
    ?cancel:Cancellation.t ->
    ?width:int ->
    ?height:int ->
    t ->
    Libtmux.Window.target ->
    (unit, Libtmux.Error.t) result
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. Client-size and window-size policies can
      affect subsequent sizing. *)

  val select_layout :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    Libtmux.Layout.t ->
    (unit, Libtmux.Error.t) result
  (** Apply a preset or validated custom layout to the window. Pane geometry
      follows tmux layout rules; capture again to observe the result. *)

  val cycle_layout :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    [ `Next | `Previous ] ->
    (unit, Libtmux.Error.t) result
  (** Select the next or previous tmux preset layout for this window. *)

  val move_pane :
    ?cancel:Cancellation.t ->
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
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Exchange pane positions without exchanging their identities or running
      processes. Both targets must belong to the same bound generation. *)

  val rotate_panes :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Window.target ->
    [ `Forward | `Backward ] ->
    (unit, Libtmux.Error.t) result
  (** Rotate pane positions in the selected direction. Pane identities and
      running processes remain attached to their panes. *)

  val zoom_pane :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Toggle the window's zoom state around this pane. *)

  val respawn_pane :
    ?cancel:Cancellation.t ->
    ?kill_running:bool ->
    t ->
    Libtmux.Pane.target ->
    Libtmux.Spawn.t ->
    (unit, Libtmux.Error.t) result
  (** Start the supplied command in the existing pane. A running process causes
      failure unless [kill_running:true] explicitly replaces it. The pane ID
      remains unchanged. *)

  val clear_history :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    (unit, Libtmux.Error.t) result
  (** Clear stored scrollback for this pane. The visible screen and running
      process remain; later captures cannot recover discarded history. *)

  val program_state :
    ?cancel:Cancellation.t ->
    t ->
    Libtmux.Pane.target ->
    (Libtmux.Program.state, Libtmux.Error.t) result
  (** Read whether the pane's program still runs or how it ended. tmux removes a
      pane whose program ends unless its [remain-on-exit] option keeps it, so an
      exit is reported only for a retained pane; a removed pane fails with
      {!Libtmux.Error.No_such_entity}. Needs tmux 3.7 or newer, as the backends'
      [Program] modules do: the result on an older daemon is
      {!Libtmux.Error.Unsupported_version}. *)

  (* END GENERATED OPERATIONS *)

  val close : t -> (unit, Libtmux.Error.t) result
  (** Close owned control clients and descriptors on the owning domain. Later
      calls retain the original cleanup result, including failure. Each owned
      helper gets 200 ms of TERM grace, followed by KILL if needed and reaping.
      This is not a whole-client deadline or a bound on uninterruptible kernel
      work. No signal targets the daemon. tmux's [exit-unattached] and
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
    let open Libtmux_unix in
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
    evaluates to [0] and removes that replacement pane. *)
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
        ends. *)

  val pane : t -> Libtmux.Pane.target
  (** The program's pane, without I/O. It stays valid until {!stop}. *)

  val window : t -> Libtmux.Window.target
  (** The window {!start} created for the program, without I/O. *)

  val wait :
    ?cancel:Cancellation.t ->
    ?timeout:float ->
    t ->
    (Libtmux.Program.exit, Libtmux.Error.t) result
  (** Wait until the program has ended, then return how. The wait follows the
      program's process, reads the exit from tmux and lets tmux close the
      terminal, which shows that it has read all output. A child the program
      left behind can hold the terminal open while it writes: the exit is then
      returned after a quarter of a second, or at [timeout] if that is sooner,
      and the screen can still change. So can a [pipe-pane] command that has
      output to read: the exit is then returned when it has read that, or at
      [timeout]. [timeout] defaults to one second; when it passes before tmux
      reports an exit the result is {!Libtmux.Error.Deadline_exceeded} and the
      program keeps running, so wait again or {!stop} it. Cancelling [cancel]
      raises {!Cancellation.Cancelled} and leaves the program as it is. A known
      exit is returned again without I/O, including after {!stop}. A pane that
      something else removed has no exit to read: the result is
      {!Libtmux.Error.No_such_entity}, and {!Libtmux.Error.Respawned} for a pane
      that was respawned. *)

  val screen :
    ?cancel:Cancellation.t ->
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
      another call goes. *)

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
      pane as {!stop} does, on every exit of [f], including an exception. An
      exception from [f] propagates after that cleanup, and a cleanup failure
      never replaces it. When [f] returns, a cleanup failure is the result. The
      cleanup needs the client: if [f] closed it, or a failed exchange did, the
      program runs on and its pane stays. *)
end

(** Apply validated plans with blocking I/O and scoped cancellation tokens.
    Execution handles retain journals and borrow existing clients; bootstrap
    handles own their newly bound clients without owning the daemon. *)
module Workspace : sig
  type t

  val submit :
    Client.t -> Libtmux_workspace.Plan.t -> (t, Libtmux.Error.t) result
  (** Allocate a generation-bound execution handle without I/O. The caller owns
      the supplied client; closing this handle leaves that client open. *)

  val submit_bootstrap :
    ?cleanup:Cleanup.t ->
    ?binary:string ->
    ?config_file:string ->
    ?timeout:float ->
    Libtmux_workspace.Plan.t ->
    (t, Libtmux.Error.t) result
  (** Allocate a handle for a missing-endpoint plan. Awaiting it starts control
      new-session and binds the same connection. The handle owns its new client;
      it never acquires ownership of the daemon. [config_file] is passed to tmux
      as [-f] when the new-session command starts the server, so it replaces the
      default configuration files; a daemon already listening on the endpoint
      has read its own configuration and ignores it. *)

  val await :
    ?cancel:Cancellation.t ->
    ?compensate_on_failure:bool ->
    t ->
    (Libtmux_workspace.Execution.receipt, Libtmux.Error.t) result
  (** Apply steps at most once per execution handle. Expected failures return
      retained receipts. On initial application, [compensate_on_failure]
      defaults to [true], attempting removal of proven newly created panes after
      failure or cancellation. Passing [false] skips that compensation.
      Cancellation propagates after recording progress and at most 500 ms of
      protected compensation; use {!inspect} afterward. *)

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
      Busy. Completed journals remain readable after close. *)
end

val with_private_daemon :
  ?cleanup:Cleanup.t ->
  ?binary:string ->
  ?config_file:string ->
  ?root:string ->
  ?session:string ->
  ?timeout:float ->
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

    On every exit of [f], including an exception, the daemon is terminated and
    reaped, the call checks that nothing answers the socket, and the directory
    is removed. An exception from [f] propagates after cleanup, and a cleanup
    failure never replaces it; failures are retained in [cleanup]. When [f]
    returns, a cleanup failure is the result. A daemon that still answers, or
    one that cannot be reaped, leaves the directory in place and returns
    {!Libtmux.Error.Filesystem} or the cleanup error with its path. Normal
    return gives [Ok] of the value of [f]. *)
