open Libtmux
open Runtime_io
module Capabilities = Libtmux__Capabilities

type backend = {
  run : 'a. 'a Command.t -> ('a, Error.t) result;
  (* Return once a descriptor is readable or the time has passed. *)
  pause : read:Unix.file_descr list -> seconds:float -> unit;
  (* Keep bounded cleanup running when the caller is being cancelled. *)
  shield : 'a. (unit -> 'a) -> 'a;
  version : string;
  timeout : float;
}

type t = {
  created : Created.t;
  mutable exit : Program.exit option;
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

let state backend t =
  get (backend.run (Operations.program_state t.created.pane))

let remove backend t =
  if not t.removed then (
    (match backend.run (Operations.kill_pane t.created.pane) with
    | Ok () -> ()
    | Error (Error.Command_failed { message; _ })
      when String.starts_with ~prefix:"can't find pane" message ->
        ()
    | Error cause -> fail cause);
    t.removed <- true)

let start backend ?cwd ?environment ~session ~program args =
  List.iter
    (fun capability ->
      if not (Capabilities.supported capability ~version:backend.version) then
        fail (Error.Unsupported_version backend.version))
    [ Capabilities.program_argv; Capabilities.program_owned ];
  let spawn = Spawn.make ?cwd ?environment (Exec { program; args }) in
  let flags, argv = Command_encoding.spawn spawn in
  (* The longest respawn this program can become, refused here as its
     admission would be, while there is no window to remove. *)
  ignore
    (Engine.encoded "respawn-pane"
       ([ "-t"; "%4294967295"; "-k" ] @ flags @ ("--" :: argv)));
  (* The program replaces the placeholder within four exchanges, each bounded by
     the timeout. *)
  let seconds =
    Float.to_int (Float.min 86_400. (Float.ceil (8. *. backend.timeout)))
  in
  let created =
    get
      (backend.run
         (Operations.create_window ~spawn:(placeholder ~seconds) session))
  in
  let t = { created; exit = None; removed = false } in
  let retain name value =
    Operations.set_option (Options.Pane created.pane) ~name value
  in
  match
    List.iter
      (fun command -> get (backend.run command))
      [
        (* The default format draws a status line over the program's screen. *)
        retain "remain-on-exit-format" (Options.Text "");
        (* From here the placeholder's end no longer closes the window. *)
        retain "remain-on-exit" (Options.Choice "on");
        Operations.respawn_pane ~kill_running:true created.pane spawn;
      ]
  with
  | () -> t
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      Cleanup.protect
        ~finally:(fun () -> backend.shield (fun () -> remove backend t))
        (fun () -> Printexc.raise_with_backtrace exn bt)

(* Run [f] on a pidfd for the process tmux reports, when two reads around the
   open agree on a program tmux has not collected: the PID cannot have been
   reused in between. *)
let with_process backend t pid f =
  match Linux.pidfd_open pid with
  | exception Unix.Unix_error _ -> ()
  | fd ->
      Fun.protect
        ~finally:(fun () -> close_fd fd)
        (fun () ->
          match state backend t with
          | Program.Running { pid = Some current } when current = pid -> f fd
          | Running _ | Ended _ -> ())

let await_exit backend t ~deadline =
  let remaining () =
    let seconds = deadline -. Linux.now () in
    if seconds <= 0. then fail Error.Deadline_exceeded;
    seconds
  in
  (* tmux reports the exit shortly after the process is gone. *)
  let rec reported interval =
    match state backend t with
    | Program.Ended exit -> exit
    | Running _ ->
        backend.pause ~read:[] ~seconds:(Float.min interval (remaining ()));
        reported (Float.min 0.05 (interval *. 2.))
  in
  match state backend t with
  | Program.Ended exit -> exit
  | Running { pid = None } -> reported 0.001
  | Running { pid = Some pid } ->
      with_process backend t pid (fun fd ->
          let rec exited () =
            if Linux.pidfd_alive fd then (
              backend.pause ~read:[ fd ] ~seconds:(remaining ());
              (* Any other wake-up is the daemon or a cancellation: asking
                 again lets either one end the wait. *)
              if Linux.pidfd_alive fd then
                match state backend t with
                | Running { pid = Some current } when current = pid -> exited ()
                | Running _ | Ended _ -> ())
          in
          exited ());
      reported 0.001

let exited backend t ~deadline =
  match t.exit with
  | Some exit -> exit
  | None -> (
      live t;
      match await_exit backend t ~deadline with
      | exit ->
          t.exit <- Some exit;
          exit
      | exception (Failure _ as exn) -> (
          let bt = Printexc.get_raw_backtrace () in
          (* While this caller waited, another one's stop can have stored the
             exit and removed the pane this one was reading. *)
          match t.exit with
          | Some exit -> exit
          | None -> Printexc.raise_with_backtrace exn bt))

let wait backend ~timeout t =
  positive "program wait timeout" timeout;
  exited backend t ~deadline:(Linux.now () +. timeout)

let screen backend ?scratch_dir t =
  live t;
  let snapshot = get (backend.run (Operations.capture ())) in
  let id = Pane.Target.id t.created.pane in
  match Snapshot.find_pane snapshot id with
  | None ->
      fail (Error.No_such_entity { kind = "pane"; id = Pane.Id.to_string id })
  | Some pane ->
      get
        (backend.run
           (Operations.capture_text ?scratch_dir pane ~start:0
              ~end_:(Pane.height pane - 1)))

let signal backend t ~kill =
  match state backend t with
  | Program.Ended _ | Running { pid = None } -> ()
  | Running { pid = Some pid } ->
      with_process backend t pid (fun fd ->
          try Linux.pidfd_send_signal fd ~kill with
          | Unix.Unix_error (Unix.ESRCH, _, _) -> ()
          | Unix.Unix_error (Unix.EPERM, _, _) ->
              fail (Error.Unsupported "signalling a program of another user"))

(* TERM, then KILL after the grace. KILL cannot be refused, so what remains is
   tmux reporting it, bounded like any exchange with the daemon. *)
let terminate backend t ~grace =
  match t.exit with
  | Some exit -> exit
  | None -> (
      live t;
      signal backend t ~kill:false;
      try exited backend t ~deadline:(Linux.now () +. grace)
      with Failure Error.Deadline_exceeded ->
        signal backend t ~kill:true;
        exited backend t ~deadline:(Linux.now () +. backend.timeout))

let stop backend ~grace t =
  positive "program stop grace" grace;
  Cleanup.protect
    ~finally:(fun () -> backend.shield (fun () -> remove backend t))
    (fun () -> terminate backend t ~grace)

let with_ backend ?cwd ?environment ~grace ~session ~program args f =
  positive "program stop grace" grace;
  let t = start backend ?cwd ?environment ~session ~program args in
  Cleanup.protect
    ~finally:(fun () ->
      backend.shield (fun () ->
          Cleanup.run
            [
              (fun () ->
                if not t.removed then
                  ignore (terminate backend t ~grace : Program.exit));
              (fun () -> remove backend t);
            ]))
    (fun () -> f t)
