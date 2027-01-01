open Libtmux
open Runtime_io
module C = Connection
module Capabilities = Libtmux__Capabilities

type cleanup_receipt = {
  cause : Error.t;
  owned_buffers : string list;
  created : Created.t list;
}

(* What a client does to a program's pane. *)
type change =
  | Respawn of unit Command.t
  (* Remove the pane, unless it runs another process than this one. *)
  | Remove of { pid : int option }

(* What a client runs: a public command, or a read of what a pane reports for
   its program. [after] runs first in the same list. *)
type _ request =
  | Command : 'a Command.t -> 'a request
  | Program : {
      pane : Pane.target;
      after : change option;
      start_command : bool;
    }
      -> Command_encoding.program_report request

type 'a state =
  | Queued
  | Not_started
  | Written
  | Acknowledged
  | Finished of ('a, Error.t) result
  | Outcome_unknown of cleanup_receipt

type t = {
  connection : C.t;
  mutable queue : packed list;
  mutable active : packed list;
  mutable admitted : int;
  mutable bytes : int;
  mutable sequence : int;
  changed : unit -> unit;
}

and 'a operation = {
  client : t;
  request : 'a request;
  wire : (string * string list) list;
  id : string;
  bytes : int;
  (* Counted against the limits on admitted commands. *)
  slot : bool;
  (* Runs before every queued command that is not. *)
  mutable urgent : bool;
  mutable state : 'a state;
  mutable released : bool;
  mutable created : Created.t list;
}

and packed = Pack : 'a operation -> packed

let create ?(changed = fun () -> ()) connection =
  {
    connection;
    queue = [];
    active = [];
    admitted = 0;
    bytes = 0;
    sequence = 0;
    changed;
  }

let set op state =
  op.state <- state;
  op.client.changed ()

let release op =
  if not op.released then (
    op.released <- true;
    if op.slot then (
      op.client.admitted <- op.client.admitted - 1;
      op.client.bytes <- op.client.bytes - op.bytes;
      C.Budget.release op.client.connection.budget op.bytes))

let cancel op =
  C.owner op.client.connection;
  match op.state with
  | Queued ->
      op.client.queue <-
        List.filter (fun (Pack other) -> other.id <> op.id) op.client.queue;
      release op;
      set op Not_started
  | Not_started | Written | Acknowledged | Finished _ | Outcome_unknown _ -> ()

(* Move a command that tmux was not sent yet ahead of those nobody hastened. *)
let hasten op =
  C.owner op.client.connection;
  op.urgent <- true;
  let urgent, rest =
    List.partition (fun (Pack op) -> op.urgent) op.client.queue
  in
  op.client.queue <- urgent @ rest

let inspect op =
  C.owner op.client.connection;
  op.state

let id op = op.id

let key = function
  | Key.Enter -> "Enter"
  | Tab -> "Tab"
  | Escape -> "Escape"
  | Backspace -> "BSpace"
  | Up -> "Up"
  | Down -> "Down"
  | Left -> "Left"
  | Right -> "Right"
  | Control c when c >= 'a' && c <= 'z' -> "C-" ^ String.make 1 c
  | Control _ ->
      fail (Error.Invalid_input "control keys require a lowercase ASCII letter")

let program_query ~pane ~start_command =
  ( "display-message",
    [
      "-p";
      "-t";
      pane;
      "-F";
      protocol
        (C.P.Metadata.format (Command_encoding.program_fields ~start_command));
    ] )

(* Hooks of [kill-pane] run for the client that sent it, and tmux 3.7 crashes
   when a hook's command prints for a control client that is gone:
   https://github.com/tmux/tmux/blob/3.7c/control.c#L412-L420
   A job of the daemon therefore sends it, from a client that stays until those
   hooks end. tmux would show the job's output or failure in the user's pane. *)
let removal (connection : C.t) ~pane ~pid =
  (* tmux expands formats in the job, and the shell then reads it. A quote after
     the [#] keeps a [\[] in the path from starting a style. *)
  let literal text =
    String.concat "##''" (String.split_on_char '#' (Filename.quote text))
  in
  let socket =
    match Endpoint.kind (Source.endpoint connection.source) with
    | Socket_path path -> literal path
    | Named_socket _ -> "#{q:socket_path}"
  in
  let replaced =
    match pid with
    | None -> "0"
    | Some pid -> Printf.sprintf "#{&&:#{pane_pid},#{!=:#{pane_pid},%d}}" pid
  in
  ( "run-shell",
    [
      "-b";
      Printf.sprintf
        "/proc/$PPID/exe -S %s if-shell -F -t %s %s '' 'kill-pane -t %s' \
         >/dev/null 2>&1 || :"
        socket pane (literal replaced) pane;
    ] )

let require_programs (connection : C.t) =
  if
    not
      (Capabilities.supported Capabilities.program_owned
         ~version:connection.version)
  then fail (Error.Unsupported_version connection.version)

let prepare : type a. C.t -> a Command.t -> (string * string list) option =
 fun connection command ->
  let pane target =
    C.target connection (Pane.Target.source target);
    Pane.Id.to_string (Pane.Target.id target)
  in
  match Command.view command with
  | Capture -> None
  | Capture_environment (scope, hidden) ->
      Some
        ( "show-environment",
          Command_encoding.environment_scope connection scope
          @ [ "-s" ]
          @ if hidden then [ "-h" ] else [] )
  | Capture_options (scope, include_inherited) ->
      ignore (get (Options.catalog ~version:connection.version));
      Some
        ( "show-options",
          Command_encoding.option_scope connection scope
          @ if include_inherited then [ "-A" ] else [] )
  | Read_option (scope, name, include_inherited) ->
      ignore (Command_encoding.option_descriptor connection scope name);
      Some
        ( "show-options",
          Command_encoding.option_scope connection scope
          @ (if include_inherited then [ "-A" ] else [])
          @ [ "--"; name ] )
  | Capture_hooks scope ->
      ignore (get (Options.catalog ~version:connection.version));
      (match scope with
      | Options.Server ->
          fail (Error.Invalid_input "hooks have no server option scope")
      | _ -> ());
      Some ("show-hooks", Command_encoding.option_scope connection scope)
  | Read_hook (scope, name, include_inherited) ->
      ignore
        (Command_encoding.option_descriptor ~hook:true connection scope name);
      Some
        ( "show-options",
          Command_encoding.option_scope connection scope
          @ (if include_inherited then [ "-A" ] else [])
          @ [ "--"; name ] )
  | Capture_text { pane; start; end_; scratch_dir } ->
      C.target connection (Pane.source pane);
      if start < 0 || end_ < start || end_ >= Pane.height pane then
        fail
          (Error.Invalid_input
             "capture rows must lie within the observed screen");
      if end_ - start + 1 > 1_000_000 / Pane.width pane then
        fail (Error.Capacity { resource = "capture cells"; limit = 1_000_000 });
      Capture_file.validate_root scratch_dir;
      None
  | Rename_window (target, name) ->
      C.target connection (Window.Target.source target);
      Some
        ( "rename-window",
          [
            "-t";
            Window.Id.to_string (Window.Target.id target);
            Command_encoding.format_text name;
          ] )
  | Rename_session (target, name) ->
      C.target connection (Session.Target.source target);
      Some
        ( "rename-session",
          [
            "-t";
            Session.Id.to_string (Session.Target.id target);
            Command_encoding.format_text name;
          ] )
  | Send_text (target, text) ->
      Some ("send-keys", [ "-t"; pane target; "-l"; "--"; text ])
  | Send_keys (target, keys) ->
      let rec bounded count = function
        | [] -> ()
        | _ :: rest ->
            if count = 65_536 then
              fail (Error.Capacity { resource = "keys"; limit = 65_536 });
            bounded (count + 1) rest
      in
      bounded 0 keys;
      Some ("send-keys", [ "-t"; pane target; "--" ] @ List.map key keys)
  | Wait_for channel | Signal channel ->
      if channel = "" then
        fail (Error.Invalid_input "wait channel must be nonempty");
      let args =
        match Command.view command with
        | Signal _ -> [ "-S"; channel ]
        | _ -> [ channel ]
      in
      Some ("wait-for", args)
  | Program_state target ->
      (* Part of the program run: its registry entry lists this call. *)
      require_programs connection;
      Some (program_query ~pane:(pane target) ~start_command:false)
  | Mutate command -> Some (Command_encoding.mutation connection command)
  | (Create_session _ | Create_window _ | Split_pane _ | Break_pane _) as
    creation ->
      Some (Command_encoding.create connection creation)

let wire : type a. C.t -> a request -> (string * string list) list =
 fun connection -> function
  | Command command -> Option.to_list (prepare connection command)
  | Program { pane; after; start_command } ->
      require_programs connection;
      C.target connection (Pane.Target.source pane);
      let id = Pane.Id.to_string (Pane.Target.id pane) in
      (match after with
        | None -> []
        | Some (Respawn command) -> Option.to_list (prepare connection command)
        | Some (Remove { pid }) -> [ removal connection ~pane:id ~pid ])
      @ [ program_query ~pane:id ~start_command ]

let queue_limit = 1_048_576

(* The bytes a list of commands takes in the queue, or the reason it could not
   be admitted to an empty one. *)
let encoded commands =
  ignore
    (List.fold_left
       (fun size arg ->
         if String.length arg > queue_limit - size then
           fail
             (Error.Capacity { resource = "command bytes"; limit = queue_limit });
         size + String.length arg)
       0
       (List.concat_map snd commands));
  (* Around the commands: the separator after each, and the command that marks
     the end of the replies. *)
  let separator = 3 and ending = 160 in
  List.fold_left
    (fun size (name, args) ->
      let size = size + separator in
      match C.P.Command.render ~max_bytes:(queue_limit - size) name args with
      | Ok text -> size + String.length text
      | Error (C.P.Malformed message) -> fail (Error.Invalid_input message)
      | Error (C.P.Limit _) ->
          fail
            (Error.Capacity
               { resource = "encoded command bytes"; limit = queue_limit }))
    ending commands

let free_slot client =
  if client.admitted >= 64 then
    fail (Error.Capacity { resource = "admitted commands"; limit = 64 })

let admit client ~slot request =
  C.owner client.connection;
  if client.connection.closed then fail Error.Closed;
  let wire = wire client.connection request in
  let bytes = match wire with [] -> 512 | commands -> encoded commands in
  if slot then (
    free_slot client;
    if bytes > queue_limit - client.bytes then
      fail
        (Error.Capacity
           { resource = "queued command bytes"; limit = queue_limit });
    C.Budget.reserve client.connection.budget bytes;
    client.admitted <- client.admitted + 1;
    client.bytes <- client.bytes + bytes);
  client.sequence <- client.sequence + 1;
  let op =
    {
      client;
      request;
      wire;
      id =
        Generation.to_string (Source.generation client.connection.source)
        ^ ":"
        ^ Int.to_string client.sequence;
      bytes;
      slot;
      urgent = false;
      state = Queued;
      released = false;
      created = [];
    }
  in
  client.queue <- client.queue @ [ Pack op ];
  client.changed ();
  op

(* Without [slot] the limits on admitted commands do not apply: for the few
   short commands that end a program, one at a time for each. *)
let submit ?(slot = true) client request =
  C.owner client.connection;
  if client.connection.closed then fail Error.Closed;
  if slot then (
    free_slot client;
    C.Budget.during client.connection.budget
      (2 * 1024 * 1024)
      (fun () -> admit client ~slot request))
  else admit client ~slot request

let finish op result =
  (match op.state with
  | Finished _ | Not_started | Outcome_unknown _ -> ()
  | Queued -> set op (Finished result)
  | Written | Acknowledged -> (
      match result with
      | Error cause
        when op.client.connection.closed
             ||
             match cause with
             | Error.Disconnected _ | Error.Outcome_unknown _
             | Error.Deadline_exceeded | Error.Closed ->
                 true
             | _ -> false ->
          set op
            (Outcome_unknown
               {
                 cause;
                 owned_buffers = op.client.connection.cleanup_buffers;
                 created = op.created;
               })
      | result -> set op (Finished result)));
  release op

let program_reply (c : C.t) ~start_command ~pane body =
  Command_encoding.program_report ~pane
    (C.singleton
       (protocol
          (C.P.Metadata.decode ~dialect:c.dialect
             ~max_field:c.lane.framer.max_frame
             ~fields:
               (List.length (Command_encoding.program_fields ~start_command))
             body)))

let execute : type a. a operation -> a =
 fun op ->
  let c = op.client.connection in
  C.check c;
  set op Written;
  let acknowledged () = set op Acknowledged in
  let wire () =
    match op.wire with
    | [ command ] -> command
    | _ -> fail (Error.Malformed_data "expected one command")
  in
  let action () =
    let name, args = wire () in
    C.no_output c ~acknowledged name args
  in
  let creation () =
    let name, args = wire () in
    let replied body = op.created <- [ Command_encoding.created c body ] in
    ignore (C.request c ~acknowledged ~replied name args);
    match op.created with
    | [ created ] -> created
    | _ -> fail (Error.Malformed_data "missing creation receipt")
  in
  let run : type a. a Command.t -> a =
   fun command ->
    match Command.view command with
    | Capture -> Acquisition.snapshot c
    | Capture_environment (scope, hidden) ->
        let _, arguments = wire () in
        Environment_io.capture c scope hidden arguments
    | Capture_options (scope, include_inherited) ->
        let _, arguments = wire () in
        Options_io.capture c scope include_inherited arguments
    | Read_option (_, name, _) ->
        let _, arguments = wire () in
        Options_io.read c name arguments
    | Capture_hooks scope ->
        let _, arguments = wire () in
        Options_io.capture ~hooks:true c scope false arguments
    | Read_hook (_, name, _) ->
        let _, arguments = wire () in
        Options_io.read c name arguments
    | Capture_text { pane; start; end_; scratch_dir } ->
        Rendered.capture ~scratch_dir c pane ~start ~end_
    | Wait_for channel ->
        C.with_auxiliary c (fun lane ->
            let body =
              C.raw lane ~pidfd:(Some c.pidfd)
                ~deadline:(Linux.now () +. c.timeout)
                ~acknowledged "wait-for" [ channel ]
            in
            if body <> "" then
              fail (Error.Outcome_unknown "unexpected wait output"))
    | Program_state target ->
        let name, arguments = wire () in
        (program_reply c ~start_command:false
           ~pane:(Pane.Id.to_string (Pane.Target.id target))
           (C.request c ~acknowledged name arguments))
          .state
    | Rename_window _ -> action ()
    | Rename_session _ -> action ()
    | Send_text _ -> action ()
    | Send_keys _ -> action ()
    | Signal _ -> action ()
    | Mutate Kill_server -> C.kill_server c
    | Mutate _ -> action ()
    | Create_session _ -> creation ()
    | Create_window _ -> creation ()
    | Split_pane _ -> creation ()
    | Break_pane _ -> creation ()
  in
  match op.request with
  | Command command -> run command
  | Program { pane; start_command; _ } -> (
      let reply body =
        program_reply c ~start_command
          ~pane:(Pane.Id.to_string (Pane.Target.id pane))
          body
      in
      match C.requests c ~acknowledged op.wire with
      | [ body ] | [ ""; body ] -> reply body
      | _ ->
          Cleanup.protect
            ~finally:(fun () -> C.close c)
            (fun () ->
              fail
                (Error.Outcome_unknown "unexpected output of a program's start"))
      )

let take client =
  match client.queue with
  | [] -> None
  | job :: rest ->
      client.queue <- rest;
      client.active <- job :: client.active;
      Some job

(* Withdraw the commands tmux was not sent, but for those that end a program. *)
let withdraw client =
  C.owner client.connection;
  List.iter (fun (Pack op) -> if op.slot then cancel op) client.queue

let retire ?(cause = Error.Closed) client =
  C.owner client.connection;
  client.connection.closed <- true;
  List.iter (fun (Pack op) -> cancel op) client.queue;
  List.iter (fun (Pack op) -> finish op (Error cause)) client.active

let close ?(cause = Error.Closed) client =
  retire ~cause client;
  Cleanup.run
    [
      (fun () -> C.close client.connection);
      (fun () ->
        Cleanup.step client.connection.lane.io.cleanup Notify_waiters
          client.changed);
    ]

let run (Pack op) =
  Fun.protect
    ~finally:(fun () ->
      op.client.active <-
        List.filter (fun (Pack other) -> other.id <> op.id) op.client.active)
    (fun () ->
      match protect (fun () -> execute op) with
      | result -> finish op result
      | exception exn ->
          let bt = Printexc.get_raw_backtrace () in
          finish op
            (Error (Error.Outcome_unknown "operation owner interrupted"));
          Cleanup.protect
            ~finally:(fun () -> close op.client)
            (fun () -> Printexc.raise_with_backtrace exn bt))

let result op =
  C.owner op.client.connection;
  match op.state with
  | Finished result -> Some result
  | Not_started -> Some (Error Error.Not_started)
  | Outcome_unknown receipt ->
      Some
        (Error
           (Error.Outcome_unknown (Format.asprintf "%a" Error.pp receipt.cause)))
  | _ -> None

let await_owned op =
  C.owner op.client.connection;
  let rec pump () =
    match result op with
    | Some result -> get result
    | None -> (
        match take op.client with
        | None -> fail Error.Busy
        | Some job ->
            run job;
            pump ())
  in
  pump ()

let await op = C.exclusive op.client.connection (fun () -> await_owned op)
