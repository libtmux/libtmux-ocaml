open Libtmux

type 'p backend = {
  run : 'a. 'a Command.t -> ('a, Error.t) result;
  start :
    ?cwd:string ->
    ?environment:(string * string) list ->
    session:Session.target ->
    program:string ->
    string list ->
    ('p, Error.t) result;
  pane : 'p -> Pane.target;
  window : 'p -> Window.target;
  wait : ?timeout:float -> 'p -> (Program.exit, Error.t) result;
  screen : 'p -> (Captured_text.t, Error.t) result;
  stop : ?grace:float -> 'p -> (Program.exit, Error.t) result;
  with_ :
    'a.
    session:Session.target ->
    program:string ->
    string list ->
    ('p -> 'a) ->
    ('a, Error.t) result;
  (* Cancel a wait on a running program, then a scope that owns one. *)
  cancelled : 'p -> session:Session.target -> Pane.target;
}

let get = function
  | Ok value -> value
  | Error error -> failwith (Format.asprintf "%a" Error.pp error)

let ending = function
  | Program.Exited status -> "exited " ^ Int.to_string status
  | Signaled (Number number) -> "signal " ^ Int.to_string number
  | Signaled (Name name) -> "signal " ^ name

let report label exit = print_endline (label ^ ": " ^ ending exit)

let first_session capture =
  Session.target (Iarray.get (Snapshot.sessions (get (capture ()))) 0)

let contains text part =
  let length = String.length part in
  let rec at index =
    index + length <= String.length text
    && (String.sub text index length = part || at (index + 1))
  in
  at 0

let exercise backend ~binary ~socket ~script ~root =
  let run command = get (backend.run command) in
  let capture () = run (Operations.capture ()) in
  let initial = capture () in
  let session = Session.target (Iarray.get (Snapshot.sessions initial) 0) in
  let gone target =
    Snapshot.find_pane (capture ()) (Pane.Target.id target) = None
  in
  let start ?cwd ?environment program args =
    get (backend.start ?cwd ?environment ~session ~program args)
  in
  let receipt name = [ ("LIBTMUX_TEST_RECEIPT", Filename.concat root name) ] in

  let program = start "/bin/sh" [ "-c"; "exit 7" ] in
  report "exits at once" (get (backend.wait program));
  assert (not (gone (backend.pane program)));
  report "stopped after exit" (get (backend.stop program));
  assert (gone (backend.pane program));
  assert (backend.screen program = Error Error.Closed);

  let program = start "/bin/sh" [ "-c"; "kill -TERM $$" ] in
  report "signals itself" (get (backend.wait program));
  ignore (get (backend.stop program));

  let program =
    start ~cwd:root ~environment:(receipt "argv.json") script
      [ "a b"; "$HOME"; ""; "semi;"; ";"; "#{pid}"; "-x" ]
  in
  report "literal arguments" (get (backend.wait ~timeout:5. program));
  let screen = (get (backend.screen program)).bytes in
  print_endline
    ("final screen: "
    ^ String.concat " | "
        (List.filter (( <> ) "") (String.split_on_char '\n' screen)));
  assert (contains screen "stdout λ" && contains screen "stderr");
  ignore (get (backend.stop program));

  let program = start ~environment:(receipt "single.json") script [] in
  report "program alone" (get (backend.wait ~timeout:5. program));
  ignore (get (backend.stop program));

  let assigned = Filename.concat root "NAME=value" in
  Unix.symlink "/bin/true" assigned;
  let program = start assigned [] in
  report "program alone, named like a variable" (get (backend.wait program));
  ignore (get (backend.stop program));

  (* tmux reports a program it could not execute as an exit like any other. *)
  let missing = Filename.concat root "missing" in
  let program = start missing [ "argument" ] in
  report "missing executable" (get (backend.wait program));
  ignore (get (backend.stop program));
  let program = start missing [] in
  report "missing executable alone" (get (backend.wait program));
  ignore (get (backend.stop program));

  let program = start "/bin/cat" [] in
  assert (backend.wait ~timeout:0.05 program = Error Error.Deadline_exceeded);
  report "stopped while running" (get (backend.stop program));
  assert (gone (backend.pane program));
  report "stopped again" (get (backend.stop program));
  report "waited after stop" (get (backend.wait program));

  let program =
    start "/bin/sh"
      [
        "-c";
        "trap '' TERM; \"$1\" -S \"$2\" wait-for -S deaf; exec cat";
        "sh";
        binary;
        socket;
      ]
  in
  run (Operations.wait_for "deaf");
  report "stopped ignoring TERM" (get (backend.stop ~grace:0.05 program));
  assert (gone (backend.pane program));

  (* A program that handles TERM ends as it chooses. *)
  let program =
    start "/bin/sh"
      [
        "-c";
        "trap 'exit 3' TERM; \"$1\" -S \"$2\" wait-for -S handles; while :; do \
         sleep 0.01; done";
        "sh";
        binary;
        socket;
      ]
  in
  run (Operations.wait_for "handles");
  report "stopped handling TERM" (get (backend.stop ~grace:5. program));
  assert (gone (backend.pane program));

  (* A child that writes on after the program. Mostly tmux sees bytes pending as
     it collects the program, and then it leaves the terminal open. The child
     ends with the terminal, or on its processor time. *)
  let child = "trap '' HUP; ulimit -t 5; yes & sleep 0.1; exit 7" in
  let rec beside attempts =
    let program = start "/bin/sh" [ "-c"; child ] in
    let waited = get (backend.wait program) in
    let held =
      match run (Operations.program_state (backend.pane program)) with
      | Ended { closed; _ } -> not closed
      | Running _ -> failwith "an ended program runs"
    in
    let stopped = get (backend.stop program) in
    assert (gone (backend.pane program));
    if held then (
      report "exits beside a child that writes" waited;
      report "stopped beside it" stopped)
    else if attempts = 0 then failwith "tmux closed every terminal"
    else beside (attempts - 1)
  in
  beside 9;

  let program = start "/bin/cat" [] in
  let lost =
    Error
      (Error.No_such_entity
         {
           kind = "pane";
           id = Pane.Id.to_string (Pane.Target.id (backend.pane program));
         })
  in
  run (Operations.kill_pane (backend.pane program));
  assert (backend.wait program = lost);
  assert (backend.stop program = lost);
  print_endline "removed by another caller: no exit, nothing left to remove";

  let owned = ref None in
  assert (
    get
      (backend.with_ ~session ~program:"/bin/cat" [] (fun program ->
           owned := Some (backend.pane program);
           assert (not (gone (backend.pane program)));
           42))
    = 42);
  assert (gone (Option.get !owned));
  (match
     backend.with_ ~session ~program:"/bin/cat" [] (fun program ->
         owned := Some (backend.pane program);
         raise Exit)
   with
  | exception Exit -> ()
  | Ok () | Error _ -> failwith "scope swallowed its exception");
  assert (gone (Option.get !owned));
  print_endline "scope: pane removed on return and on exception";

  let program = start "/bin/cat" [] in
  let scoped = backend.cancelled program ~session in
  report "stopped after cancelled wait" (get (backend.stop program));
  assert (gone scoped);
  print_endline "cancellation: program kept, scope removed";

  (* tmux numbers windows in order, so two programs around the refused starts
     show whether one of those cost the session a window. *)
  let numbered () =
    let program = start "/bin/cat" [] in
    ignore (get (backend.stop program));
    let id = Window.Id.to_string (Window.Target.id (backend.window program)) in
    int_of_string (String.sub id 1 (String.length id - 1))
  in
  let before = numbered () in
  List.iter
    (fun (cwd, program) ->
      assert (
        match backend.start ?cwd ~session ~program [] with
        | Error (Error.Invalid_input _) -> true
        | Ok _ | Error _ -> false))
    [ (None, ""); (None, "-x"); (Some "relative", "/bin/cat") ];
  List.iter
    (fun (label, environment, args) ->
      print_endline
        (label ^ ": "
        ^
        match backend.start ~environment ~session ~program:"/bin/cat" args with
        | Error (Error.Invalid_input _) -> "invalid input"
        | Error (Error.Capacity { resource; limit }) ->
            Printf.sprintf "%s limited to %d" resource limit
        | Error error -> failwith (Format.asprintf "%a" Error.pp error)
        | Ok _ -> failwith "started"))
    [
      ("NUL in an argument", [], [ "a\000b" ]);
      ("too many arguments", [], List.init 4097 (fun _ -> "x"));
      ( "too many variables",
        List.init 257 (fun index -> ("V" ^ Int.to_string index, "")),
        [] );
      (* These commands alone are under 1 MiB. The marker that ends their
         replies takes the request over it. *)
      ("a request over the limit", [], [ String.make 1_048_300 'x' ]);
    ];
  let created = numbered () - before - 1 in
  print_endline ("refused starts: windows created: " ^ Int.to_string created);
  let final = capture () in
  assert (Iarray.length (Snapshot.panes final) = 1);
  assert (Iarray.length (Snapshot.windows final) = 1);
  print_endline "cleanup: every program pane is gone, the session remains"

(* Another client starts a process of its own in a program's pane. No call may
   report that process's exit or screen as the program's, signal it or remove
   its pane. *)
(* Arguments of a shell that ignores the hangup, signals the channel "ready"
   and stays. *)
let deaf script ~binary ~socket =
  [
    "-c";
    "trap '' HUP" ^ script
    ^ "; \"$1\" -S \"$2\" wait-for -S ready; exec sleep 60";
    "sh";
    binary;
    socket;
  ]

let gone pid =
  let rec wait attempts =
    match Unix.kill pid 0 with
    | () when attempts > 0 ->
        Unix.sleepf 0.01;
        wait (attempts - 1)
    | () -> failwith "the program still runs"
    | exception Unix.Unix_error (Unix.ESRCH, _, _) -> ()
  in
  wait 200

let respawned backend ~binary ~socket =
  let run command = get (backend.run command) in
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let start program args = get (backend.start ~session ~program args) in
  let respawn ?(delay = "0") pane command =
    let id = Pane.Id.to_string (Pane.Target.id pane) in
    Unix.create_process "/bin/sh"
      (Array.of_list
         ([ "sh"; "-c"; "sleep \"$1\"; shift; exec \"$@\""; "sh"; delay ]
         @ [ binary; "-S"; socket; "respawn-pane"; "-k"; "-t"; id ]
         @ command))
      Unix.stdin Unix.stdout Unix.stderr
  in
  let finished client =
    match Unix.waitpid [] client with
    | _, Unix.WEXITED 0 -> ()
    | _ -> failwith "the other client failed"
  in
  let state pane = run (Operations.program_state pane) in
  let running pane =
    match state pane with
    | Program.Running { pid = Some pid } -> pid
    | Running _ | Ended _ -> failwith "no running process"
  in
  let rec ended pane =
    match state pane with
    | Program.Ended { closed = true; _ } -> ()
    | Running _ | Ended _ ->
        Unix.sleepf 0.002;
        ended pane
  in
  let show label value result =
    print_endline
      (label ^ ": "
      ^
      match result with
      | Ok result -> value result
      | Error (Error.Respawned _) -> "respawned"
      | Error error -> Format.asprintf "%a" Error.pp error)
  in
  (* What the other client started still runs, and only this removes it. *)
  let untouched label pane pid =
    assert (running pane = pid);
    run (Operations.kill_pane pane);
    print_endline (label ^ ": the other process runs on")
  in

  (* The same command again, so only the process ID tells the two apart. *)
  let program = start "/bin/cat" [] in
  let pane = backend.pane program in
  finished (respawn pane []);
  let pid = running pane in
  show "respawned, wait" ending (backend.wait program);
  show "respawned, screen" (fun _ -> "read") (backend.screen program);
  show "respawned, stop" ending (backend.stop program);
  untouched "respawned" pane pid;

  let program = start "/bin/sh" [ "-c"; "exit 7" ] in
  let pane = backend.pane program in
  finished (respawn pane [ "/bin/sh"; "-c"; "exit 5" ]);
  ended pane;
  show "respawned and ended, wait" ending (backend.wait program);
  show "respawned and ended, stop" ending (backend.stop program);
  ended pane;
  run (Operations.kill_pane pane);

  (* Without a command of its own, tmux 3.8 shows nothing of the respawn once
     its process has ended, and stop then removes the pane. *)
  let program = start "/bin/sh" [ "-c"; "exit 7" ] in
  let pane = backend.pane program in
  finished (respawn pane []);
  ended pane;
  show "same command again, wait" ending (backend.wait program);
  show "same command again, stop" ending (backend.stop program);
  ignore (backend.run (Operations.kill_pane pane));

  let program = start "/bin/cat" [] in
  let pane = backend.pane program in
  let client = respawn ~delay:"0.2" pane [ "/bin/sh"; "-c"; "exit 0" ] in
  show "respawned during a wait" ending (backend.wait ~timeout:5. program);
  finished client;
  show "stop after it" ending (backend.stop program);
  run (Operations.kill_pane pane);

  let owned = ref None in
  let scope f =
    backend.with_ ~session ~program:"/bin/cat" [] (fun program ->
        let pane = backend.pane program in
        finished (respawn pane [ "/bin/cat" ]);
        owned := Some (pane, running pane);
        f ())
  in
  let left label =
    let pane, pid = Option.get !owned in
    untouched label pane pid
  in
  show "respawned in a scope" Fun.id (scope (fun () -> "returned"));
  left "that scope";
  (match scope (fun () -> raise Exit) with
  | exception Exit -> ()
  | Ok () | Error _ -> failwith "scope swallowed its exception");
  left "a scope that raised";

  let program = start "/bin/sh" [ "-c"; "exit 7" ] in
  let pane = backend.pane program in
  show "ended before it, wait" ending (backend.wait program);
  finished (respawn pane [ "/bin/cat" ]);
  let pid = running pane in
  show "ended before it, screen" (fun _ -> "read") (backend.screen program);
  show "ended before it, stop" ending (backend.stop program);
  show "ended before it, wait again" ending (backend.wait program);
  untouched "ended before it" pane pid;
  show "ended before it, stop without a pane" ending (backend.stop program);

  (* A program that ignores the hangup outlives its terminal. *)
  let shell script = start "/bin/sh" (deaf script ~binary ~socket) in
  let program = shell " TERM" in
  run (Operations.wait_for "ready");
  let pane = backend.pane program in
  let own = running pane in
  finished (respawn pane [ "/bin/cat" ]);
  let pid = running pane in
  Unix.kill own 0;
  show "outlives its pane, stop" ending (backend.stop ~grace:0.05 program);
  gone own;
  untouched "outlives its pane" pane pid;
  let program = shell "; exec </dev/null >/dev/null 2>&1" in
  run (Operations.wait_for "ready");
  show "closed its terminal, stop" ending (backend.stop program)

module U = Libtmux_unix
module E = Libtmux_eio

let unix ?timeout ~binary endpoint f =
  let client = get (U.Client.connect ?timeout ~binary endpoint) in
  Fun.protect
    ~finally:(fun () -> get (U.Client.close client))
    (fun () -> f client)

let eio ?timeout ~binary endpoint f =
  Eio_main.run (fun env ->
      Eio.Switch.run (fun sw ->
          let client =
            get
              (E.Client.connect ?timeout ~sw ~binary
                 ~process_mgr:(Eio.Stdenv.process_mgr env)
                 ~mono_clock:(Eio.Stdenv.mono_clock env)
                 endpoint)
          in
          Fun.protect
            ~finally:(fun () -> get (E.Client.close client))
            (fun () -> f client)))

(* A daemon older than the first release that runs a program: every call that
   starts one or reads one's exit must refuse it. *)
let refused calls =
  List.iter
    (fun (name, call) ->
      match call () with
      | Error (Error.Unsupported_version version) ->
          print_endline (name ^ " refused: tmux " ^ version)
      | Error error -> failwith (Format.asprintf "%a" Error.pp error)
      | Ok () -> print_endline (name ^ " was not refused"))
    calls

(* A daemon whose after-new-window hook fails: tmux creates the window and the
   client that asked cannot learn of it. *)
let abandoned start =
  match start () with
  | Error (Error.Outcome_unknown _) ->
      print_endline "Program.start: outcome unknown"
  | Error error -> failwith (Format.asprintf "%a" Error.pp error)
  | Ok () -> failwith "the hook did not fail the creation"

(* Two callers of one handle, as two fibers are: while the first waits, the
   second stops the program and removes its pane. A waiter yields in the
   runner's pause, so the second caller runs there. Then replies of tmux that
   the runner has to do without. *)
let raced ~binary ~socket =
  let module Connection = Libtmux_unix__Connection in
  let module Engine = Libtmux_unix__Engine in
  let module Io = Libtmux_unix__Runtime_io in
  let module Runner = Libtmux_unix__Program_runner in
  let connection =
    Connection.connect ~io:(Io.blocking ()) ~binary
      (Endpoint.socket_path socket)
  in
  let engine = Engine.create connection in
  Fun.protect ~finally:(fun () -> Engine.close engine) @@ fun () ->
  let ask : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    Io.protect (fun () -> Engine.await_owned (Engine.submit engine request))
  in
  let pause ~read ~seconds = ignore (Unix.select read [] [] seconds) in
  let backend =
    Runner.
      {
        run = ask;
        check = ignore;
        pause;
        shield = (fun f -> f ());
        hold = Connection.hold connection;
        let_go = Connection.let_go connection;
        version = connection.version;
        timeout = 1.;
      }
  in
  let session =
    first_session (fun () -> ask (Command (Operations.capture ())))
  in
  let program = Runner.start backend ~session ~program:"/bin/cat" [] in
  let stopped = ref None in
  let waiter =
    {
      backend with
      Runner.pause =
        (fun ~read ~seconds ->
          if !stopped = None then
            stopped := Some (Runner.stop backend ~grace:1. program);
          pause ~read ~seconds);
    }
  in
  (match Runner.wait waiter ~timeout:5. program with
  | exit -> report "waited beside a stop" exit
  | exception Io.Failure error ->
      failwith (Format.asprintf "the waiter lost the exit: %a" Error.pp error));
  report "that stop" (Option.get !stopped);
  (* tmux can cut a state short after it started the program: each read here
     fails once first. *)
  let cut = ref false and started = ref 0 in
  let cutting : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    match request with
    | Program { after; _ } when not !cut ->
        if after <> None then incr started;
        ignore (ask request);
        cut := true;
        Error (Error.Malformed_data "truncated metadata row")
    | Program { after = Some _; _ } -> failwith "the program was started twice"
    | _ ->
        cut := false;
        ask request
  in
  let cutting = { backend with Runner.run = cutting } in
  let program =
    Runner.start cutting ~session ~program:"/bin/sh" [ "-c"; "exit 7" ]
  in
  report "read past cut replies" (Runner.wait cutting ~timeout:1. program);
  report "that stop too" (Runner.stop cutting ~grace:1. program);
  assert (!started = 1);
  (* From 3.8a an emptied pane names no terminal. *)
  let without_terminal : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    match request with
    | Program _ ->
        Result.map
          (fun (report : Libtmux_unix__Command_encoding.program_report) ->
            { report with emptied = true })
          (ask request)
    | Command _ -> ask request
  in
  let program = Runner.start backend ~session ~program:"/bin/cat" [] in
  (match
     Runner.wait
       { backend with Runner.run = without_terminal }
       ~timeout:1. program
   with
  | _ -> failwith "the pane holds no program"
  | exception Io.Failure (Error.Respawned _) ->
      print_endline "a pane without a terminal: respawned");
  report "that stop as well" (Runner.stop backend ~grace:1. program);
  (* tmux takes too long to print a start command near the size limit, so a
     long one is not asked for. *)
  let asked = ref [] in
  let asking : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    (match request with
    | Program { start_command; _ } -> asked := start_command :: !asked
    | Command _ -> ());
    ask request
  in
  let asking = { backend with Runner.run = asking } in
  List.iter
    (fun size ->
      asked := [];
      let program =
        Runner.start asking ~session ~program:"/bin/true"
          [ String.make size 'x' ]
      in
      let exit = Runner.wait asking ~timeout:1. program in
      ignore (Runner.stop asking ~grace:1. program);
      report
        (Printf.sprintf "%d bytes, start command %s" size
           (match List.sort_uniq compare !asked with
           | [ true ] -> "compared"
           | [ false ] -> "not compared"
           | _ -> "mixed"))
        exit)
    [ 16_000; 17_000 ]

(* Another client takes the program out of its pane, as tmux can from 3.8. That
   release reports the hangup as the program's end, and 3.8a reports none. *)
let emptied backend ~binary ~socket =
  let run command = get (backend.run command) in
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let outcome = function
    | Ok exit -> ending exit
    | Error (Error.Respawned _) -> "respawned"
    | Error error -> Format.asprintf "%a" Error.pp error
  in
  let empty pane =
    let id = Pane.Id.to_string (Pane.Target.id pane) in
    let input = Unix.openfile "/dev/null" [ O_RDONLY; O_CLOEXEC ] 0 in
    let client =
      Unix.create_process binary
        [| binary; "-S"; socket; "respawn-pane"; "-k"; "-E"; "-t"; id |]
        input Unix.stdout Unix.stderr
    in
    Unix.close input;
    assert (snd (Unix.waitpid [] client) = Unix.WEXITED 0)
  in
  (* Removes the pane where [stop] leaves it. *)
  let kill pane = ignore (backend.run (Operations.kill_pane pane)) in

  let program = get (backend.start ~session ~program:"/bin/cat" []) in
  let pane = backend.pane program in
  empty pane;
  print_endline ("emptied, wait: " ^ outcome (backend.wait program));
  print_endline ("emptied, stop: " ^ outcome (backend.stop program));
  kill pane;

  let program =
    get (backend.start ~session ~program:"/bin/sh" (deaf "" ~binary ~socket))
  in
  let pane = backend.pane program in
  run (Operations.wait_for "ready");
  let pid =
    match run (Operations.program_state pane) with
    | Running { pid = Some pid } -> pid
    | Running _ | Ended _ -> failwith "no running process"
  in
  empty pane;
  print_endline
    ("outlives an emptied pane, stop: " ^ outcome (backend.stop program));
  gone pid;
  kill pane

(* A hook of the daemon blocks the queue tmux runs event hooks in. *)
let hooked backend =
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let outcome = function
    | Ok exit -> ending exit
    | Error error -> Format.asprintf "%a" Error.pp error
  in
  for _ = 1 to 10 do
    let program =
      get (backend.start ~session ~program:"/bin/sh" [ "-c"; "exit 7" ])
    in
    let waited = outcome (backend.wait program) in
    let stopped = outcome (backend.stop program) in
    print_endline ("beside a slow hook: " ^ waited ^ ", stopped: " ^ stopped)
  done

(* An Eio caller that goes away while tmux creates the window or starts the
   program, whose replies the stand-in for tmux holds back, and during a stop's
   grace. The program ignores the hangup and TERM. *)
let interrupted ~socket ~root client =
  let session = first_session (fun () -> E.Client.capture client) in
  let tmux = Sys.getenv "LIBTMUX_STANDIN_TMUX" in
  (* Apart from the client, which takes nothing else up during a held reply. *)
  let wait_for channel =
    Eio_unix.run_in_systhread (fun () ->
        let waiter =
          Unix.create_process tmux
            [| "tmux"; "-S"; socket; "wait-for"; channel |]
            Unix.stdin Unix.stdout Unix.stderr
        in
        let rec reap () =
          try ignore (Unix.waitpid [] waiter)
          with Unix.Unix_error (Unix.EINTR, _, _) -> reap ()
        in
        reap ())
  in
  let own = Filename.concat root "own" in
  let arguments =
    [
      "-c";
      "trap '' HUP; trap '\"$1\" -S \"$2\" wait-for -S asked' TERM; echo $$ \
       >\"$3\"; \"$1\" -S \"$2\" wait-for -S running; n=0; while [ $n -lt 500 \
       ]; do sleep 0.01; n=$((n + 1)); done";
      "sh";
      tmux;
      socket;
      own;
    ]
  in
  let start () = E.Program.start client ~session ~program:"/bin/sh" arguments in
  let removed () =
    assert (Iarray.length (Snapshot.panes (get (E.Client.capture client))) = 1)
  in
  let ended () =
    let pid = In_channel.with_open_text own In_channel.input_all in
    gone (int_of_string (String.trim pid))
  in
  let cancel_start ~on =
    let cancelled, cancel = Eio.Promise.create () in
    Eio.Fiber.both
      (fun () ->
        Eio.Fiber.first
          (fun () ->
            match start () with
            | Ok _ -> failwith "start ignored cancellation"
            | Error error -> failwith (Format.asprintf "%a" Error.pp error))
          (fun () ->
            wait_for on;
            Eio.Promise.resolve cancel ()))
      (fun () ->
        Eio.Promise.await cancelled;
        Eio_unix.sleep 0.1;
        close_out (open_out (Filename.concat root on)));
    removed ()
  in
  cancel_start ~on:"created";
  assert (not (Sys.file_exists own));
  print_endline "start cancelled before the program: nothing is left";
  cancel_start ~on:"running";
  ended ();
  print_endline "start cancelled after it: the program is gone";
  let program = get (start ()) in
  wait_for "running";
  Eio.Fiber.first
    (fun () ->
      match E.Program.stop ~grace:30. program with
      | Ok _ | Error _ -> failwith "stop ignored cancellation")
    (fun () -> wait_for "asked");
  removed ();
  ended ();
  assert (E.Program.stop program = Error Error.Closed);
  print_endline "stop cancelled during the grace: the program is gone"

let () =
  let binary = Sys.argv.(1) and socket = Sys.argv.(2) in
  let endpoint = Endpoint.socket_path socket in
  let script = Sys.argv.(4) and root = Sys.argv.(5) in
  let program = "/bin/cat" in
  let modes ~capture ~start ~with_ ~state =
    let snapshot = get (capture ()) in
    let session = Session.target (Iarray.get (Snapshot.sessions snapshot) 0) in
    let pane = Pane.target (Iarray.get (Snapshot.panes snapshot) 0) in
    let start () = Result.map ignore (start ~session ~program []) in
    match script with
    | "refused" ->
        refused
          [
            ("Program.start", start);
            ("Program.with_", fun () -> with_ ~session ~program [] ignore);
            ("Client.program_state", fun () -> Result.map ignore (state pane));
          ]
    | _ -> abandoned start
  in
  (* A short exchange timeout keeps the abandoned window's life short. *)
  let timeout =
    if script = "abandoned" then Some (float_of_string root) else None
  in
  let exercise backend =
    match script with
    | "respawned" -> respawned backend ~binary ~socket
    | "hooked" -> hooked backend
    | "emptied" -> emptied backend ~binary ~socket
    | _ -> exercise backend ~binary ~socket ~script ~root
  in
  match (Sys.argv.(3), script) with
  | "unix", ("refused" | "abandoned") ->
      unix ?timeout ~binary endpoint (fun client ->
          modes
            ~capture:(fun () -> U.Client.capture client)
            ~start:(U.Program.start client)
            ~with_:(fun ~session ~program args f ->
              U.Program.with_ client ~session ~program args f)
            ~state:(U.Client.program_state client))
  | _, ("refused" | "abandoned") ->
      eio ?timeout ~binary endpoint (fun client ->
          modes
            ~capture:(fun () -> E.Client.capture client)
            ~start:(E.Program.start client)
            ~with_:(fun ~session ~program args f ->
              E.Program.with_ client ~session ~program args f)
            ~state:(E.Client.program_state client))
  | "unix", "raced" -> raced ~binary ~socket
  | "eio", "interrupted" ->
      eio ~timeout:5. ~binary endpoint (interrupted ~socket ~root)
  | "unix", _ ->
      unix ~binary endpoint (fun client ->
          exercise
            {
              run = (fun command -> U.Client.run client command);
              start =
                (fun ?cwd ?environment ~session ~program args ->
                  U.Program.start ?cwd ?environment client ~session ~program
                    args);
              pane = U.Program.pane;
              window = U.Program.window;
              wait = (fun ?timeout program -> U.Program.wait ?timeout program);
              screen =
                (fun program -> U.Program.screen ~scratch_dir:root program);
              stop = U.Program.stop;
              with_ =
                (fun ~session ~program args f ->
                  U.Program.with_ client ~session ~program args f);
              cancelled =
                (fun program ~session ->
                  U.Cancellation.with_ (fun cancel ->
                      U.Cancellation.cancel cancel;
                      (match U.Program.wait ~cancel ~timeout:5. program with
                      | exception U.Cancellation.Cancelled -> ()
                      | Ok _ | Error _ -> failwith "wait ignored cancellation");
                      let owned = ref None in
                      match
                        U.Program.with_ client ~session ~program:"/bin/cat" []
                          (fun scoped ->
                            owned := Some (U.Program.pane scoped);
                            ignore (U.Program.wait ~cancel ~timeout:5. scoped))
                      with
                      | exception U.Cancellation.Cancelled -> Option.get !owned
                      | Ok () | Error _ -> failwith "scope ignored cancellation"));
            })
  | _ ->
      eio ~binary endpoint (fun client ->
          exercise
            {
              run = (fun command -> E.Client.run client command);
              start =
                (fun ?cwd ?environment ~session ~program args ->
                  E.Program.start ?cwd ?environment client ~session ~program
                    args);
              pane = E.Program.pane;
              window = E.Program.window;
              wait = (fun ?timeout program -> E.Program.wait ?timeout program);
              screen =
                (fun program -> E.Program.screen ~scratch_dir:root program);
              stop = E.Program.stop;
              with_ =
                (fun ~session ~program args f ->
                  E.Program.with_ client ~session ~program args f);
              cancelled =
                (fun program ~session ->
                  let waiting, started = Eio.Promise.create () in
                  Eio.Fiber.first
                    (fun () ->
                      Eio.Promise.resolve started ();
                      match E.Program.wait ~timeout:5. program with
                      | Ok _ | Error _ -> failwith "wait ignored cancellation")
                    (fun () -> Eio.Promise.await waiting);
                  let owned, entered = Eio.Promise.create () in
                  Eio.Fiber.first
                    (fun () ->
                      match
                        E.Program.with_ client ~session ~program:"/bin/cat" []
                          (fun scoped ->
                            Eio.Promise.resolve entered (E.Program.pane scoped);
                            ignore (E.Program.wait ~timeout:5. scoped))
                      with
                      | Ok () | Error _ -> failwith "scope ignored cancellation")
                    (fun () -> Eio.Promise.await owned));
            })
