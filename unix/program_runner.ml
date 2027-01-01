open Libtmux
open Runtime_io
module Capabilities = Libtmux__Capabilities

(* What becomes of a command when its caller is cancelled, and whether a full
   queue can refuse it. *)
type step =
  (* Nobody waits for it any longer. *)
  | Reading
  (* It is withdrawn from the queue. Once tmux was sent it, the caller waits for
     its result, to learn what there is to remove. *)
  | Starting
  (* As [Reading], and a full queue takes it. *)
  | Stopping
  (* It runs in any case, then ahead of the queue, and a full queue takes it. *)
  | Removing

let takes_slot = function
  | Reading | Starting -> true
  | Stopping | Removing -> false

type backend = {
  step : step;
  run : 'a. step -> 'a Engine.request -> ('a, Error.t) result;
  (* Raise if the caller is being cancelled or the client is closing. *)
  check : unit -> unit;
  (* Return once a descriptor is readable, the time has passed, the client has
     closed or its daemon is gone. Cancelling the caller ends it, but not while
     [Removing]. *)
  pause : step -> read:Unix.file_descr list -> seconds:float -> unit;
  (* Let this time pass, also for a client that is closed. *)
  sleep : float -> unit;
  (* Counts the panes this client's calls removed. *)
  removals : int ref;
  (* Keep a descriptor until it is let go of or the client closes. *)
  hold : Unix.file_descr -> Connection.held;
  let_go : Connection.held -> unit;
  version : string;
  timeout : float;
}

(* What tmux reported for the program in the exchange that started it. *)
type identity = {
  (* Unknown when that report was cut and tmux 3.8 had closed the program's
     terminal before the next one. *)
  pid : int option;
  (* Unknown for a command over [comparable] bytes. *)
  start_command : string option;
}

type t = {
  created : Created.t;
  (* Known once the program is started. *)
  mutable identity : identity option;
  (* The program's process, while its exit is not known. *)
  mutable process : Connection.held option;
  (* The exit tmux reported last, and the one a caller was given. *)
  mutable reported : Program.exit option;
  mutable exit : Program.exit option;
  (* Another client respawned the pane. Later reports can hide that again. *)
  mutable replaced : bool;
  mutable removed : bool;
}

let pane t = t.created.pane
let window t = t.created.window

(* Holds the new pane open until the pane keeps its exit, and ends by itself
   after [seconds]: tmux then closes a window this client created without
   learning of it, unless [remain-on-exit] keeps it. Where sleep(1) is missing
   it reads a terminal nothing types into. *)
let placeholder ~seconds =
  Spawn.make
    (Exec
       {
         program = "/bin/sh";
         args =
           [ "-c"; "sleep \"$1\" || read -r _"; "sh"; Int.to_string seconds ];
       })

let positive name value =
  if (not (Float.is_finite value)) || value <= 0. then
    fail (Error.Invalid_input (name ^ " must be finite and positive"))

let live t = if t.removed then fail Error.Closed
let at step backend = { backend with step }
let run backend command = get (backend.run backend.step (Command command))
let rest backend = backend.pause backend.step

(* tmux joins a pane's start command anew for every report, in time that grows
   with the square of the arguments: a second for some near the size limit. *)
let comparable = 16_384

(* Read what the pane reports, after a command if one is given. From 3.7 tmux
   cuts a reply that took it over 100 ms to expand. A cut state
   does not decode, and reading it changes nothing, so ask again. *)
let read backend ?after ~start_command pane =
  let rec read backend ?after again =
    match backend.run backend.step (Program { pane; after; start_command }) with
    | Error (Error.Malformed_data _) when again > 0 ->
        read
          (* The program runs now, and its caller must learn of it. *)
          (if after = None then backend else at Removing backend)
          (again - 1)
    | report -> get report
  in
  read backend ?after 2

let pid (Program.Running { pid } | Ended { pid; _ }) = pid

(* What tmux reports for the program. The state of a process another client
   started in the pane is an error, never the program's state. A missing
   process ID says nothing: tmux 3.8 reports none once the terminal is closed. *)
let report backend ?after t =
  let check_replaced () =
    if t.replaced then
      fail
        (Error.Respawned
           { pane = Pane.Id.to_string (Pane.Target.id t.created.pane) })
  in
  check_replaced ();
  let asked =
    match t.identity with
    | Some { start_command = Some _; _ } -> true
    | Some _ | None -> false
  in
  let report = read backend ?after ~start_command:asked t.created.pane in
  Option.iter
    (fun known ->
      let pid = pid report.state in
      t.replaced <-
        report.emptied
        || (pid <> None && pid <> known.pid)
        || report.start_command <> known.start_command)
    t.identity;
  check_replaced ();
  (match report.state with
  | Ended { exit; _ } -> t.reported <- Some exit
  | Running _ -> ());
  report

let state backend t = (report backend t).state

let let_go backend t =
  Option.iter backend.let_go t.process;
  t.process <- None

let longer interval = Float.min 0.05 (interval *. 2.)

(* Whether the daemon ends, as it does with its last pane. It waits until the
   client has gone. *)
let daemon_ends backend t =
  let pid = Source.server_pid (Pane.Target.source t.created.pane) in
  match Linux.pidfd_open pid with
  | exception Unix.Unix_error (Unix.ESRCH, _, _) -> true
  | fd ->
      let rec ends attempts =
        (not (Linux.pidfd_alive fd))
        || attempts > 0
           &&
           (backend.sleep 0.01;
            ends (attempts - 1))
      in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> ends 25)

(* Remove the pane unless it was respawned: what runs there now is not the
   program. The daemon does that in a job of its own, so look until the pane is
   gone. Many jobs at once take turns, so the limit starts again whenever the
   pane of another call goes. Only a look that began after the deadline counts
   as late, because it can have waited for its turn. *)
let remove backend t =
  if not t.removed then (
    let limit = 8. *. backend.timeout in
    let rec gone ~removals ~deadline interval =
      rest backend ~read:[] ~seconds:interval;
      let now = Linux.now () in
      ignore (state backend t : Program.state);
      if !(backend.removals) <> removals then look (longer interval)
      else if now > deadline then fail Error.Deadline_exceeded
      else gone ~removals ~deadline (longer interval)
    and look interval =
      gone ~removals:!(backend.removals)
        ~deadline:(Linux.now () +. limit)
        interval
    in
    (try
       if t.identity <> None then ignore (state backend t : Program.state);
       let pid = Option.bind t.identity (fun known -> known.pid) in
       ignore
         (report backend ~after:(Engine.Remove { pid }) t
           : Command_encoding.program_report);
       try look 0.004
       with
       | Failure (Error.Disconnected _ | Error.Closed | Error.Outcome_unknown _)
       when daemon_ends backend t
       ->
         ()
     with Failure (Error.No_such_entity _) -> ());
    t.removed <- true;
    incr backend.removals;
    let_go backend t)

(* Start the program, record what tmux reports for it in the same exchange and
   hold its process by pidfd while it runs. A second report shows that tmux had
   not collected the process, so its ID was not reused before the open. *)
let launch backend t ~start_command respawn =
  let first =
    read (at Starting backend) ~after:(Engine.Respawn respawn) ~start_command
      t.created.pane
  in
  (* Killing a process that is not known to be the program is no cleanup. *)
  let backend = at Removing backend in
  t.identity <-
    Some { pid = pid first.state; start_command = first.start_command };
  match first.state with
  | Ended _ | Running { pid = None } -> ()
  | Running { pid = Some pid } -> (
      match Linux.pidfd_open pid with
      | exception Unix.Unix_error (Unix.ESRCH, _, _) -> ()
      | fd -> (
          t.process <- Some (backend.hold fd);
          match state backend t with
          | Running _ -> ()
          | Ended _ -> let_go backend t))

(* The pidfd names the program whatever its pane holds. *)
let signal t ~kill =
  match t.process with
  | None | Some { descriptor = None } -> ()
  | Some { descriptor = Some fd } -> (
      try Linux.pidfd_send_signal fd ~kill with
      | Unix.Unix_error (Unix.ESRCH, _, _) -> ()
      | Unix.Unix_error (Unix.EPERM, _, _) ->
          fail (Error.Unsupported "signalling a program of another user"))

(* The last a caller can ask of a program: kill it if it still runs, because it
   can outlive its terminal, and remove its pane. *)
let dispose backend t =
  Cleanup.run
    [
      (fun () -> signal t ~kill:true);
      (fun () -> remove (at Removing backend) t);
      (fun () -> let_go backend t);
    ]

let start backend ?cwd ?environment ~session ~program args =
  List.iter
    (fun capability ->
      if not (Capabilities.supported capability ~version:backend.version) then
        fail (Error.Unsupported_version backend.version))
    [ Capabilities.program_argv; Capabilities.program_owned ];
  let spawn = Spawn.make ?cwd ?environment (Exec { program; args }) in
  let flags, argv = Command_encoding.spawn spawn in
  let start_command =
    List.fold_left (fun size arg -> size + String.length arg + 1) 0 argv
    <= comparable
  in
  (* The longest request this program can become, refused here as its admission
     would be, while there is no window to remove. *)
  let pane = "%4294967295" in
  ignore
    (Engine.encoded
       [
         ("respawn-pane", [ "-t"; pane; "-k" ] @ flags @ ("--" :: argv));
         Engine.program_query ~pane ~start_command;
       ]);
  (* The program replaces the placeholder within three exchanges, each bounded
     by the timeout. *)
  let seconds =
    Float.to_int (Float.min 86_400. (Float.ceil (8. *. backend.timeout)))
  in
  let created =
    backend.check ();
    run (at Starting backend)
      (Operations.create_window ~spawn:(placeholder ~seconds) session)
  in
  let t =
    {
      created;
      identity = None;
      process = None;
      reported = None;
      exit = None;
      replaced = false;
      removed = false;
    }
  in
  let scope = Options.Pane created.pane in
  let set name value = run backend (Operations.set_option scope ~name value) in
  match
    backend.check ();
    (* The default format draws a status line over the program's screen. *)
    set "remain-on-exit-format" (Options.Text "");
    (* From here the placeholder's end no longer closes the window. *)
    set "remain-on-exit" (Options.Choice "on");
    launch backend t ~start_command
      (Operations.respawn_pane ~kill_running:true created.pane spawn);
    (* Nobody could end the program of a caller or a client that is gone. *)
    backend.check ()
  with
  | () -> t
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      Cleanup.protect
        ~finally:(fun () -> dispose backend t)
        (fun () -> Printexc.raise_with_backtrace exn bt)

let remaining ~deadline =
  let seconds = deadline -. Linux.now () in
  if seconds <= 0. then fail Error.Deadline_exceeded;
  seconds

(* Wait until the program's process is gone. This polls a duplicate, because
   another caller can let go of the descriptor meanwhile. Any other wake-up is
   the daemon or a close: [check] lets either one end the wait. *)
let follow backend t ~deadline ~check =
  match t.process with
  | None | Some { descriptor = None } -> ()
  | Some { descriptor = Some fd } ->
      let fd = Unix.dup ~cloexec:true fd in
      Fun.protect
        ~finally:(fun () -> close_fd fd)
        (fun () ->
          while Linux.pidfd_alive fd do
            rest backend ~read:[ fd ] ~seconds:(remaining ~deadline);
            if Linux.pidfd_alive fd then check ()
          done)

(* How long a known exit waits for tmux to close the terminal, which shows that
   all output was read. tmux leaves it open for a child of the program when
   bytes were pending as it collected the program. It also does while a
   [pipe-pane] command still has output to read, and removing the pane would
   throw that output away, so a pipe gets all the time the caller has. *)
let closing = 0.25

let settle backend t ~deadline ~piped =
  let soon = Float.min deadline (Linux.now () +. closing) in
  let rec look ~piped interval =
    let left = (if piped then deadline else soon) -. Linux.now () in
    if left > 0. then (
      rest backend ~read:[] ~seconds:(Float.min interval left);
      match report backend t with
      | { state = Ended { closed = true; _ }; _ } -> ()
      | { piped; _ } -> look ~piped (longer interval))
  in
  look ~piped 0.001

let await_exit backend t ~deadline =
  (* tmux reports the exit shortly after the process is gone. *)
  let rec reported interval =
    match report backend t with
    | { state = Ended { exit; closed; _ }; piped; _ } ->
        if not closed then settle backend t ~deadline ~piped;
        exit
    | { state = Running _; _ } ->
        rest backend ~read:[]
          ~seconds:(Float.min interval (remaining ~deadline));
        reported (longer interval)
  in
  let check () = ignore (state backend t : Program.state) in
  check ();
  follow backend t ~deadline ~check;
  reported 0.001

let exited backend t ~deadline =
  match t.exit with
  | Some exit -> exit
  | None -> (
      live t;
      let known exit =
        t.exit <- Some exit;
        let_go backend t;
        exit
      in
      match await_exit backend t ~deadline with
      | exit -> known exit
      | exception (Failure _ as exn) -> (
          let bt = Printexc.get_raw_backtrace () in
          (* A look at the pane can fail after an earlier one, or another
             caller's, learnt the exit: that caller's stop removes the pane. *)
          match t.reported with
          | Some exit -> known exit
          | None -> Printexc.raise_with_backtrace exn bt))

let wait backend ~timeout t =
  positive "program wait timeout" timeout;
  exited backend t ~deadline:(Linux.now () +. timeout)

let screen backend ?scratch_dir t =
  live t;
  let snapshot = run backend (Operations.capture ()) in
  let id = Pane.Target.id t.created.pane in
  match Snapshot.find_pane snapshot id with
  | None ->
      fail (Error.No_such_entity { kind = "pane"; id = Pane.Id.to_string id })
  | Some pane ->
      let rows =
        run backend
          (Operations.capture_text ?scratch_dir pane ~start:0
             ~end_:(Pane.height pane - 1))
      in
      (* A pane that still holds the program held it when the rows were read. *)
      ignore (state backend t : Program.state);
      rows

(* TERM, then KILL after the grace. KILL cannot be refused, so what remains is
   tmux reporting it, bounded like any exchange with the daemon. *)
let terminate backend t ~grace =
  match t.exit with
  | Some exit -> exit
  | None -> (
      live t;
      let lost = function
        | Failure (Error.Respawned _ | Error.No_such_entity _) -> true
        | _ -> false
      in
      let check () =
        try ignore (state backend t : Program.state)
        with exn when lost exn -> ()
      in
      check ();
      signal t ~kill:false;
      let deadline = Linux.now () +. grace in
      try
        try exited backend t ~deadline
        with Failure Error.Deadline_exceeded ->
          signal t ~kill:true;
          exited backend t ~deadline:(Linux.now () +. backend.timeout)
      with exn when lost exn ->
        (* No pane reports the program's end any more, and a program can
           outlive its terminal. *)
        let bt = Printexc.get_raw_backtrace () in
        (try follow backend t ~deadline ~check
         with Failure Error.Deadline_exceeded -> signal t ~kill:true);
        let_go backend t;
        Printexc.raise_with_backtrace exn bt)

let stop backend ~grace t =
  positive "program stop grace" grace;
  Cleanup.protect
    ~finally:(fun () -> dispose backend t)
    (fun () -> terminate (at Stopping backend) t ~grace)

let with_ backend ?cwd ?environment ~grace ~session ~program args f =
  positive "program stop grace" grace;
  let t = start backend ?cwd ?environment ~session ~program args in
  Cleanup.protect
    ~finally:(fun () ->
      Cleanup.run
        [
          (fun () ->
            if not t.removed then
              ignore (terminate (at Removing backend) t ~grace : Program.exit));
          (fun () -> dispose backend t);
        ])
    (fun () -> f t)
