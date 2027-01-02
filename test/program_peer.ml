open Libtmux

type 'p backend = {
  run : 'a. 'a Command.t -> ('a, Error.t) result;
  submit : 'a. 'a Command.t -> (unit, Error.t) result;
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

(* The number of a new window, which tmux never uses twice: two of them show
   how many windows were made in between. *)
let numbered (run : 'a. 'a Command.t -> ('a, Error.t) result) session =
  let created = get (run (Operations.create_window session)) in
  get (run (Operations.kill_pane created.pane));
  let id = Window.Id.to_string (Window.Target.id created.window) in
  int_of_string (String.sub id 1 (String.length id - 1))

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

  let vt_script =
    "import os, subprocess, sys\n"
    ^ "assert os.fsencode(sys.argv[1]) == b'line1\\nline2', repr(sys.argv[1])\n"
    ^ "assert os.fsencode(sys.argv[2]) == b'\\xff\\xfe', repr(sys.argv[2])\n"
    ^ "sys.stdout.buffer.write(b'\\x1b[31mred\\x1b[0m   \\nold\\rnew\\n' + \
       '\\u4e2de\\u0301\\n'.encode() + b'bad:\\xff\\xfe\\n' + b'w'*90 + \
       b'\\nEND\\n')\n" ^ "sys.stdout.flush()\n"
    ^ "show = [sys.argv[3], '-S', sys.argv[4], 'capture-pane', '-p', '-t', \
       os.environ['TMUX_PANE']]\n"
    ^ "while b'END' not in subprocess.run(show, capture_output=True, \
       check=True).stdout:\n" ^ "    pass\n"
  in
  let program =
    start "/usr/bin/python3"
      [ "-c"; vt_script; "line1\nline2"; "\xff\xfe"; binary; socket ]
  in
  report "vt and unicode" (get (backend.wait ~timeout:5. program));
  let vt_screen = (get (backend.screen program)).bytes in
  assert (not (contains vt_screen "\027["));
  assert (contains vt_screen "red\nnew\n\xe4\xb8\xade\xcc\x81\n");
  assert (contains vt_screen "bad:\xef\xbf\xbd\xef\xbf\xbd\n");
  assert (contains vt_screen (String.make 80 'w' ^ "\n" ^ String.make 10 'w'));
  ignore (get (backend.stop program));

  let alt_script =
    "import os, subprocess, sys\n"
    ^ "sys.stdout.buffer.write(b'normal\\n\\x1b[?1049halt-line')\n"
    ^ "sys.stdout.flush()\n"
    ^ "show = [sys.argv[1], '-S', sys.argv[2], 'capture-pane', '-p', '-t', \
       os.environ['TMUX_PANE']]\n"
    ^ "while b'alt-line' not in subprocess.run(show, capture_output=True, \
       check=True).stdout:\n" ^ "    pass\n" ^ "sys.exit(0)\n"
  in
  let program = start "/usr/bin/python3" [ "-c"; alt_script; binary; socket ] in
  report "alternate screen" (get (backend.wait ~timeout:5. program));
  let alt_screen = (get (backend.screen program)).bytes in
  assert (contains alt_screen "alt-line");
  assert (not (contains alt_screen "normal"));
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
  let fill () =
    for _ = 1 to 64 do
      get (backend.submit (Operations.signal "nobody"))
    done;
    assert (
      match backend.submit (Operations.signal "nobody") with
      | Error (Error.Capacity { limit = 64; _ }) -> true
      | Ok () | Error _ -> false)
  in
  let program = start "/bin/cat" [] in
  fill ();
  report "stopped behind a full queue" (get (backend.stop program));
  get
    (backend.with_ ~session ~program:"/bin/cat" [] (fun program ->
         owned := Some (backend.pane program);
         fill ()));
  assert (gone (Option.get !owned));
  print_endline "scope that leaves a full queue: pane removed";

  let program = start "/bin/cat" [] in
  let scoped = backend.cancelled program ~session in
  report "stopped after cancelled wait" (get (backend.stop program));
  assert (gone scoped);
  print_endline "cancellation: program kept, scope removed";

  let before = numbered backend.run session in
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
  let created = numbered backend.run session - before - 1 in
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

let respawn ?(delay = "0") ~binary ~socket pane command =
  let id = Pane.Id.to_string (Pane.Target.id pane) in
  Unix.create_process "/bin/sh"
    (Array.of_list
       ([ "sh"; "-c"; "sleep \"$1\"; shift; exec \"$@\""; "sh"; delay ]
       @ [ binary; "-S"; socket; "respawn-pane"; "-k"; "-t"; id ]
       @ command))
    Unix.stdin Unix.stdout Unix.stderr

let finished client =
  match Unix.waitpid [] client with
  | _, Unix.WEXITED 0 -> ()
  | _ -> failwith "the other client failed"

(* A command of another client. *)
let other ~binary ~socket arguments =
  let client =
    Unix.create_process binary
      (Array.of_list ([ binary; "-S"; socket ] @ arguments))
      Unix.stdin Unix.stdout Unix.stderr
  in
  finished client

(* Arguments of a shell that runs [script] once [release] is called, or after
   ten seconds. *)
let held script ~socket =
  let go = socket ^ ".go" in
  ( [
      "-c";
      "n=0; until [ -e \"$1\" ] || [ $n -ge 500 ]; do sleep 0.02; n=$((n + \
       1)); done; " ^ script;
      "sh";
      go;
    ],
    fun f ->
      close_out (open_out go);
      Fun.protect f ~finally:(fun () -> Sys.remove go) )

let respawned backend ~binary ~socket =
  let run command = get (backend.run command) in
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let start program args = get (backend.start ~session ~program args) in
  let respawn = respawn ~binary ~socket in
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

  (* The same command again, so only the process ID tells the two apart. Once
     that process has ended tmux 3.8 shows nothing of the respawn. *)
  let waits, release = held "exit 7" ~socket in
  let program = start "/bin/sh" waits in
  let pane = backend.pane program in
  let asked label =
    show (label ^ ", wait") ending (backend.wait program);
    show (label ^ ", screen") (fun _ -> "read") (backend.screen program);
    show (label ^ ", stop") ending (backend.stop program)
  in
  finished (respawn pane []);
  let pid = running pane in
  asked "respawned";
  assert (running pane = pid);
  release (fun () -> ended pane);
  asked "respawned, asked again";
  ended pane;
  run (Operations.kill_pane pane);
  print_endline "respawned: the other process was left alone";

  let program = start "/bin/cat" [] in
  let pane = backend.pane program in
  finished (respawn pane [ "/bin/sh"; "-c"; "exit 5" ]);
  ended pane;
  show "respawned and ended, wait" ending (backend.wait program);
  show "respawned and ended, stop" ending (backend.stop program);
  ended pane;
  run (Operations.kill_pane pane);

  (* Without a command of its own, tmux 3.8 shows nothing of the respawn once
     its process has ended, and stop then removes the pane. *)
  let program = start "/bin/sh" waits in
  let pane = backend.pane program in
  finished (respawn pane []);
  release (fun () -> ended pane);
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

let connecting ?timeout ~binary endpoint f =
  Eio_main.run (fun env ->
      f (fun sw ->
          get
            (E.Client.connect ?timeout ~sw ~binary
               ~process_mgr:(Eio.Stdenv.process_mgr env)
               ~mono_clock:(Eio.Stdenv.mono_clock env)
               endpoint)))

let connected connect f =
  Eio.Switch.run (fun sw ->
      let client = connect sw in
      Fun.protect
        ~finally:(fun () -> get (E.Client.close client))
        (fun () -> f client))

let eio ?timeout ~binary endpoint f =
  connecting ?timeout ~binary endpoint (fun connect -> connected connect f)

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
    Connection.connect ~timeout:5. ~io:(Io.blocking ()) ~binary
      (Endpoint.socket_path socket)
  in
  let engine = Engine.create connection in
  Fun.protect ~finally:(fun () -> Engine.close engine) @@ fun () ->
  let ask : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    Io.protect (fun () -> Engine.await_owned (Engine.submit engine request))
  in
  let pause _ ~read ~seconds = ignore (Unix.select read [] [] seconds) in
  let backend =
    Runner.
      {
        step = Reading;
        run = (fun _ request -> ask request);
        check = ignore;
        pause;
        sleep = Unix.sleepf;
        removals = connection.removals;
        hold = Connection.hold connection;
        let_go = Connection.let_go connection;
        version = connection.version;
        timeout = connection.timeout;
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
        (fun step ~read ~seconds ->
          if !stopped = None then
            stopped := Some (Runner.stop backend ~grace:1. program);
          pause step ~read ~seconds);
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
        (match after with
        | Some (Respawn _) -> incr started
        | Some (Remove _) | None -> ());
        ignore (ask request);
        cut := true;
        Error (Error.Malformed_data "truncated metadata row")
    | Program { after = Some _; _ } -> failwith "the program was started twice"
    | _ ->
        cut := false;
        ask request
  in
  let cutting =
    { backend with Runner.run = (fun _ request -> cutting request) }
  in
  let program =
    Runner.start cutting ~session ~program:"/bin/sh" [ "-c"; "exit 7" ]
  in
  report "read past cut replies" (Runner.wait cutting ~timeout:1. program);
  report "that stop too" (Runner.stop cutting ~grace:1. program);
  assert (!started = 1);
  (* A caller cancelled as tmux cuts the reply of the respawn still learns which
     process to end, and that it is the program. This one ignores the hangup. *)
  let cancelled = ref false and removed = ref false in
  let reports = ref 0 and started = ref None in
  let cancelling : type a.
      Runner.step -> a Engine.request -> (a, Error.t) result =
   fun step request ->
    (match step with
    | Removing -> ()
    | Reading | Starting | Stopping -> if !cancelled then raise Exit);
    let reply = ask request in
    match (request, reply) with
    | Program { after = Some (Remove _); _ }, _ ->
        removed := true;
        reply
    | Program { after; _ }, Ok report when not !removed ->
        incr reports;
        (match report.state with
        | Running { pid = Some pid } -> started := Some pid
        | Running _ | Ended _ -> ());
        if after = None then reply
        else (
          cancelled := true;
          Error (Error.Malformed_data "truncated metadata row"))
    | _ -> reply
  in
  (match
     Runner.start
       {
         backend with
         run = cancelling;
         check = (fun () -> if !cancelled then raise Exit);
       }
       ~session ~program:"/bin/sh"
       [ "-c"; "trap '' HUP; exec sleep 60" ]
   with
  | _ -> failwith "start ignored cancellation"
  | exception Exit -> ());
  (* The cut report, the one after it, a second that proves the process, and the
     one before the pane is removed. *)
  assert (!reports = 4);
  gone (Option.get !started);
  print_endline "start cancelled past a cut reply: the program is gone";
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
       { backend with Runner.run = (fun _ request -> without_terminal request) }
       ~timeout:1. program
   with
  | _ -> failwith "the pane holds no program"
  | exception Io.Failure (Error.Respawned _) ->
      print_endline "a pane without a terminal: respawned");
  (* A handle that learnt this keeps to it, whatever the pane reports later. *)
  (match Io.protect (fun () -> Runner.stop backend ~grace:1. program) with
  | Error (Error.Respawned _) ->
      print_endline "a pane without a terminal, stop: respawned"
  | Ok _ | Error _ -> failwith "stop forgot the respawn");
  ignore (ask (Command (Operations.kill_pane (Runner.pane program))));
  (* A child of the program can hold the terminal open for longer than a caller
     has, and the pane can go while a wait for the terminal still runs. *)
  let holding ~goes =
    let ended = ref false and gone = ref false in
    let holding : type a. a Engine.request -> (a, Error.t) result =
     fun request ->
      match request with
      | Program _ when !gone ->
          Error (Error.No_such_entity { kind = "pane"; id = "%0" })
      | Program _ ->
          Result.map
            (fun (report : Libtmux_unix__Command_encoding.program_report) ->
              match report.state with
              | Running _ -> report
              | Ended state ->
                  ended := true;
                  { report with state = Ended { state with closed = false } })
            (ask request)
      | Command _ -> ask request
    in
    {
      backend with
      Runner.run = (fun _ request -> holding request);
      pause =
        (fun step ~read ~seconds ->
          (* The wait for the terminal watches no descriptor. *)
          if !ended && read = [] then gone := goes;
          pause step ~read ~seconds);
    }
  in
  List.iter
    (fun (goes, label) ->
      let program =
        Runner.start backend ~session ~program:"/bin/sh" [ "-c"; "exit 7" ]
      in
      let before = Unix.gettimeofday () in
      let exit = Runner.wait (holding ~goes) ~timeout:5. program in
      assert (Unix.gettimeofday () -. before < 2.5);
      ignore (Runner.stop backend ~grace:1. program);
      report label exit)
    [
      (false, "a terminal that stays open"); (true, "a pane that goes meanwhile");
    ];
  (* The pane goes after the first report of the exit, which [wait] did not
     need. *)
  let program =
    Runner.start backend ~session ~program:"/bin/sh" [ "-c"; "sleep 0.1" ]
  in
  let seen = ref false in
  let once : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    match request with
    | Program _ when !seen ->
        Error (Error.No_such_entity { kind = "pane"; id = "%0" })
    | Program _ ->
        Result.map
          (fun (report : Libtmux_unix__Command_encoding.program_report) ->
            (match report.state with
            | Running _ -> ()
            | Ended _ -> seen := true);
            report)
          (ask request)
    | Command _ -> ask request
  in
  Unix.sleepf 0.3;
  let exit =
    Runner.wait
      { backend with Runner.run = (fun _ request -> once request) }
      ~timeout:1. program
  in
  ignore (Runner.stop backend ~grace:1. program);
  report "a pane that goes after the exit" exit;
  (* Another client respawns the pane after the last look at it. *)
  let program =
    Runner.start backend ~session ~program:"/bin/sh" [ "-c"; "exit 7" ]
  in
  let pane = Runner.pane program in
  let late : type a. a Engine.request -> (a, Error.t) result =
   fun request ->
    (match request with
    | Program { after = Some (Remove _); _ } ->
        finished (respawn ~binary ~socket pane [ "/bin/cat" ])
    | Program _ | Command _ -> ());
    ask request
  in
  (match
     Io.protect (fun () ->
         Runner.stop
           { backend with Runner.run = (fun _ request -> late request) }
           ~grace:1. program)
   with
  | Error (Error.Respawned _) -> ()
  | Ok _ | Error _ -> failwith "stop missed the respawn");
  (* The daemon takes a moment to remove a pane. *)
  Unix.sleepf 0.5;
  (match ask (Command (Operations.program_state pane)) with
  | Ok (Running _) -> ()
  | Ok (Ended _) | Error _ -> failwith "the other process is gone");
  ignore (ask (Command (Operations.kill_pane pane)));
  print_endline "respawned as it is removed: the other process runs on";
  assert (!(backend.removals) > 0);
  (* The daemon takes a second to begin the removal. Without a sign that other
     panes go, a stop waits for eight timeouts. *)
  other ~binary ~socket
    [ "set-option"; "-s"; "command-alias[100]"; "run-shell=run-shell -d 1" ];
  let delayed ?(beside = false) timeout =
    let program = Runner.start backend ~session ~program:"/bin/cat" [] in
    let run : type a. a Engine.request -> (a, Error.t) result =
     fun request ->
      if beside then incr backend.removals;
      ask request
    in
    let backend = { backend with Runner.timeout; run = (fun _ -> run) } in
    (program, Io.protect (fun () -> Runner.stop backend ~grace:1. program))
  in
  report "removed late, stop" (get (snd (delayed 0.5)));
  report "removed late beside others, stop"
    (get (snd (delayed ~beside:true 0.02)));
  (match delayed 0.02 with
  | program, Error Error.Deadline_exceeded ->
      report "removed too late, second stop"
        (Runner.stop backend ~grace:1. program)
  | _, (Ok _ | Error _) -> failwith "stop did not give up");
  other ~binary ~socket [ "set-option"; "-su"; "command-alias[100]" ];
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
  let asking =
    { backend with Runner.run = (fun _ request -> asking request) }
  in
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

(* Another client logs the pane through a command that reads late. tmux keeps
   the pane alive for that, and would lose the rest of the log with it. *)
let piped backend ~binary ~socket =
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let log = socket ^ ".log" in
  let arguments, release = held "seq 1 20000; exit 7" ~socket in
  let program = get (backend.start ~session ~program:"/bin/sh" arguments) in
  let id = Pane.Id.to_string (Pane.Target.id (backend.pane program)) in
  other ~binary ~socket
    [ "pipe-pane"; "-t"; id; "sleep 0.6; exec cat >'" ^ log ^ "'" ];
  release (fun () ->
      report "piped, wait" (get (backend.wait ~timeout:10. program)));
  report "piped, stop" (get (backend.stop program));
  let rec rows attempts =
    let text = In_channel.with_open_bin log In_channel.input_all in
    let count = List.length (String.split_on_char '\n' text) - 1 in
    if count = 20_000 || attempts = 0 then count
    else (
      Unix.sleepf 0.02;
      rows (attempts - 1))
  in
  Printf.printf "piped, rows in the log: %d\n%!" (rows 100);
  Sys.remove log;
  (* The exit outlives a caller that does not wait for the pipe. *)
  let arguments, release = held "seq 1 20000; exit 7" ~socket in
  let program = get (backend.start ~session ~program:"/bin/sh" arguments) in
  let id = Pane.Id.to_string (Pane.Target.id (backend.pane program)) in
  other ~binary ~socket [ "pipe-pane"; "-t"; id; "exec sleep 10" ];
  release (fun () ->
      report "piped for longer, wait" (get (backend.wait ~timeout:1.5 program)));
  report "piped for longer, stop" (get (backend.stop program))

(* Hooks of the daemon block the queue tmux runs event hooks in. Another client
   then puts a process of its own in the pane, and it ends at once. *)
let hooked backend ~binary ~socket =
  let session = first_session (fun () -> backend.run (Operations.capture ())) in
  let outcome = function
    | Ok exit -> ending exit
    | Error (Error.Respawned _) -> "respawned"
    | Error error -> Format.asprintf "%a" Error.pp error
  in
  for _ = 1 to 10 do
    let program =
      get (backend.start ~session ~program:"/bin/sh" [ "-c"; "exit 7" ])
    in
    let waited = outcome (backend.wait program) in
    let stopped = outcome (backend.stop program) in
    print_endline ("beside a slow hook: " ^ waited ^ ", stopped: " ^ stopped)
  done;
  let theirs = Program.Exited 42 in
  List.iter
    (fun (label, program, args) ->
      let program = get (backend.start ~session ~program args) in
      let pane = backend.pane program in
      finished
        (respawn ~binary ~socket pane
           [ "/bin/sh"; "-c"; "echo theirs; exit 42" ]);
      let rec ended () =
        match get (backend.run (Operations.program_state pane)) with
        | Ended { exit; closed = true; _ } -> assert (exit = theirs)
        | Running _ | Ended _ ->
            Unix.sleepf 0.002;
            ended ()
      in
      ended ();
      let waited = outcome (backend.wait program) in
      let read =
        outcome (Result.map (fun _ -> theirs) (backend.screen program))
      in
      let stopped = outcome (backend.stop program) in
      ended ();
      get (backend.run (Operations.kill_pane pane));
      Printf.printf "%s, replaced, wait: %s, screen: %s, stop: %s\n%!" label
        waited read stopped)
    [ ("running", "/bin/cat", []) ]

exception Sibling

(* An Eio caller that goes away while tmux creates the window or starts the
   program, whose replies the stand-in for tmux holds back, and during a stop's
   grace or in a scope. It is cancelled alone, or with the switch that holds its
   client. The program ignores the hangup and TERM. *)
let interrupted ~socket ~root connect =
  connected connect @@ fun client ->
  let session client = first_session (fun () -> E.Client.capture client) in
  let tmux = Sys.getenv "LIBTMUX_STANDIN_TMUX" in
  (* Apart from the client, which takes nothing else up during a held reply. *)
  let tmux_wait arguments =
    Eio_unix.run_in_systhread (fun () ->
        let waiter =
          Unix.create_process tmux
            (Array.append [| "tmux"; "-S"; socket; "wait-for" |] arguments)
            Unix.stdin Unix.stdout Unix.stderr
        in
        let rec reap () =
          try ignore (Unix.waitpid [] waiter)
          with Unix.Unix_error (Unix.EINTR, _, _) -> reap ()
        in
        reap ())
  in
  let wait_for channel = tmux_wait [| channel |] in
  (* A second signal nobody waits for takes the first back, so wait once for each
     window and for each program. *)
  let running () =
    wait_for "created";
    wait_for "running"
  in
  let own = Filename.concat root "own" in
  let arguments ~on_term =
    [
      "-c";
      "trap '' HUP; trap '" ^ on_term
      ^ "' TERM; echo $$ >\"$3\"; \"$1\" -S \"$2\" wait-for -S running; n=0; \
         while [ $n -lt 250 ]; do sleep 0.02; n=$((n + 1)); done";
      "sh";
      tmux;
      socket;
      own;
    ]
  in
  let stubborn = arguments ~on_term:":" in
  let start client =
    E.Program.start client ~session:(session client) ~program:"/bin/sh"
  in
  let removed () =
    assert (Iarray.length (Snapshot.panes (get (E.Client.capture client))) = 1)
  in
  let ended () =
    let pid = In_channel.with_open_text own In_channel.input_all in
    gone (int_of_string (String.trim pid));
    Sys.remove own
  in
  (* Cancel [f] at a moment it chooses, then let a held reply through. *)
  let alone ~until ~cancelled f =
    Eio.Fiber.first
      (fun () -> f client)
      (fun () ->
        until ();
        cancelled ())
  in
  let with_client ~until ~cancelled f =
    match
      Eio.Switch.run (fun sw ->
          let client = connect sw in
          Eio.Fiber.fork ~sw (fun () ->
              until ();
              cancelled ();
              raise Sibling);
          f client)
    with
    | () -> failwith "the switch did not fail"
    | exception Sibling -> ()
  in
  let with_closed_client ~until ~cancelled f =
    with_client ~until ~cancelled (fun client ->
        Eio.Fiber.both
          (fun () ->
            Fun.protect Eio.Fiber.await_cancel ~finally:(fun () ->
                get (E.Client.close client)))
          (fun () -> f client))
  in
  let cancel_start how ~on ~until =
    let held = Filename.concat root on in
    let cancelled, cancel = Eio.Promise.create () in
    Eio.Fiber.both
      (fun () ->
        how ~until ~cancelled:(Eio.Promise.resolve cancel) (fun client ->
            match start client stubborn with
            | Ok _ -> failwith "start ignored cancellation"
            | Error error -> failwith (Format.asprintf "%a" Error.pp error)))
      (fun () ->
        Eio.Promise.await cancelled;
        Eio_unix.sleep 0.1;
        close_out (open_out held));
    removed ()
  in
  let cancel_scope how ?grace arguments =
    let entered, enter = Eio.Promise.create () in
    how
      ~until:(fun () -> Eio.Promise.await entered)
      ~cancelled:ignore
      (fun client ->
        match
          E.Program.with_ ?grace client ~session:(session client)
            ~program:"/bin/sh" arguments (fun _ ->
              running ();
              Eio.Promise.resolve enter ();
              (* The scope has a cleanup of its own, and the client waits. *)
              Fun.protect Eio.Fiber.await_cancel ~finally:(fun () ->
                  Eio.Cancel.protect (fun () -> Eio_unix.sleep 0.1)))
        with
        | Ok () | Error _ -> failwith "scope ignored cancellation");
    removed ()
  in
  List.iter
    (fun (how, label) ->
      cancel_start how ~on:"created" ~until:(fun () -> wait_for "created");
      assert (not (Sys.file_exists own));
      print_endline
        ("start cancelled" ^ label ^ " before the program: nothing is left");
      cancel_start how ~on:"running" ~until:running;
      ended ();
      print_endline
        ("start cancelled" ^ label ^ " after it: the program is gone");
      cancel_scope how stubborn;
      ended ();
      print_endline ("scope cancelled" ^ label ^ ": the program is gone");
      List.iter
        (fun name -> Sys.remove (Filename.concat root name))
        [ "created"; "running" ])
    [
      (alone, "");
      (with_client, " with its client");
      (with_closed_client, " beside a close");
    ];
  (* Nobody is cancelled here: a close, or the end of the client's own switch,
     ends a start whose reply the stand-in holds back. *)
  let close_during ~on ~until ~by call =
    let opened, hold = Eio.Promise.create () in
    let closing, close = Eio.Promise.create () in
    Eio.Fiber.all
      [
        (fun () ->
          Eio.Switch.run (fun sw ->
              let other = connect sw in
              Eio.Promise.resolve hold other;
              until ();
              Eio.Promise.resolve close ();
              by other));
        (fun () ->
          match call (Eio.Promise.await opened) with
          | Error Error.Closed -> ()
          | Error error -> failwith (Format.asprintf "%a" Error.pp error)
          | Ok () -> failwith "the call ignored the close");
        (fun () ->
          Eio.Promise.await closing;
          Eio_unix.sleep 0.1;
          close_out (open_out (Filename.concat root on)));
      ];
    removed ()
  in
  let started other = Result.map ignore (start other stubborn) in
  let scoped other =
    E.Program.with_ other ~session:(session other) ~program:"/bin/sh" stubborn
      (fun _ -> failwith "the function of the scope ran")
  in
  let close other = get (E.Client.close other) in
  close_during started ~on:"created" ~by:close ~until:(fun () ->
      wait_for "created");
  print_endline "start beside a close: nothing is left";
  List.iter
    (fun (by, label) ->
      List.iter
        (fun (call, name) ->
          close_during call ~on:"running" ~by ~until:running;
          ended ();
          Sys.remove (Filename.concat root "running");
          print_endline
            (name ^ label ^ " after the program: the program is gone"))
        [ (started, "start"); (scoped, "scope") ])
    [ (close, " beside a close"); (ignore, " past its client's switch") ];
  close_out (open_out (Filename.concat root "running"));
  cancel_scope alone ~grace:5. (arguments ~on_term:"rm \"$3\"; exit 0");
  assert (not (Sys.file_exists own));
  print_endline "scope cancelled: the program handled TERM";
  let program =
    get (start client (arguments ~on_term:"\"$1\" -S \"$2\" wait-for -S asked"))
  in
  running ();
  Eio.Fiber.first
    (fun () ->
      match E.Program.stop ~grace:30. program with
      | Ok _ | Error _ -> failwith "stop ignored cancellation")
    (fun () -> wait_for "asked");
  removed ();
  ended ();
  assert (E.Program.stop program = Error Error.Closed);
  print_endline "stop cancelled during the grace: the program is gone";
  (* A close does not wait for the scope it is called in. *)
  let entered, enter = Eio.Promise.create () in
  with_client
    ~until:(fun () -> Eio.Promise.await entered)
    ~cancelled:ignore
    (fun client ->
      ignore
        (E.Program.with_ client ~session:(session client) ~program:"/bin/cat" []
           (fun program ->
             Eio.Promise.resolve enter (E.Program.pane program);
             Fun.protect Eio.Fiber.await_cancel ~finally:(fun () ->
                 get (E.Client.close client)))));
  let remove pane =
    match
      Snapshot.find_pane (get (E.Client.capture client)) (Pane.Target.id pane)
    with
    | Some pane ->
        get (E.Client.run client (Operations.kill_pane (Pane.target pane)))
    | None -> failwith "the pane is gone"
  in
  remove (Eio.Promise.await entered);
  print_endline "closed in a cancelled scope: its pane stays";
  (* The close ends the wait, not its timeout. *)
  Eio.Switch.run (fun sw ->
      let other = connect sw in
      let program =
        get
          (E.Program.start other ~session:(session other) ~program:"/bin/cat" [])
      in
      let closed_at = ref 0. in
      let exit, () =
        Eio.Fiber.pair
          (fun () -> E.Program.wait ~timeout:30. program)
          (fun () ->
            Eio_unix.sleep 0.1;
            closed_at := Unix.gettimeofday ();
            get (E.Client.close other))
      in
      assert (exit = Error Error.Closed);
      let took = Unix.gettimeofday () -. !closed_at in
      if took >= 0.5 then failwith (Printf.sprintf "closed after %.2f s" took);
      remove (E.Program.pane program));
  print_endline "wait beside a close: closed"

(* An Eio caller cancelled while ten commands of others, which a hook of the
   daemon slows, wait ahead of its own. *)
let queued connect =
  connected connect @@ fun client ->
  let run command = E.Client.run client command in
  let session = first_session (fun () -> E.Client.capture client) in
  let queue client =
    List.init 10 (fun _ ->
        get
          (E.Client.submit client
             (Operations.set_option Options.Server ~name:"buffer-limit"
                (Options.Integer 50L))))
  in
  let cancelled_behind label f =
    let ahead = queue client in
    Eio.Fiber.first
      (fun () ->
        f ();
        failwith "the call ignored cancellation")
      (fun () -> ());
    print_endline
      (label ^ ": "
      ^
      match get (E.Operation.inspect (List.nth ahead 9)) with
      | Queued -> "before the queue is empty"
      | _ -> "after the whole queue");
    List.iter (fun op -> get (E.Client.await op)) ahead
  in
  let before = numbered run session in
  cancelled_behind "cancelled start returns" (fun () ->
      ignore (E.Program.start client ~session ~program:"/bin/cat" []));
  Printf.printf "windows it created: %d\n%!" (numbered run session - before - 1);
  let program = get (E.Program.start client ~session ~program:"/bin/cat" []) in
  cancelled_behind "cancelled stop returns" (fun () ->
      ignore (E.Program.stop ~grace:30. program));
  assert (Iarray.length (Snapshot.panes (get (E.Client.capture client))) = 1);
  print_endline "its pane is removed";
  (* A close takes back what tmux was not sent, of others and of a start. *)
  let before = numbered run session in
  Eio.Switch.run (fun sw ->
      let other = connect sw in
      let session = first_session (fun () -> E.Client.capture other) in
      let ahead = queue other in
      Eio.Fiber.both
        (fun () ->
          match E.Program.start other ~session ~program:"/bin/cat" [] with
          | Error Error.Closed -> ()
          | Error error -> failwith (Format.asprintf "%a" Error.pp error)
          | Ok _ -> failwith "start ignored the close")
        (fun () -> get (E.Client.close other));
      print_endline
        ("close beside a queued start returns: "
        ^
        match get (E.Operation.inspect (List.nth ahead 9)) with
        | Not_started -> "before the queue is empty"
        | _ -> "after the whole queue"));
  Printf.printf "windows that start created: %d\n%!"
    (numbered run session - before - 1)

(* How long a close waits. Two scopes, cancelled together, close each other's
   client, so each close would wait for the other until its limit ends it. Any
   step of a call that ends a program starts that limit again, and the longest
   grace is part of it. *)
let limited ~root connect =
  connected connect @@ fun client ->
  Eio.Switch.run (fun sw ->
      (* A snapshot fails when a window appears while it is taken. *)
      let opened () =
        let client = connect sw in
        (client, first_session (fun () -> E.Client.capture client))
      in
      let one = opened () and two = opened () in
      let three = opened () and four = opened () and five = opened () in
      let cancelled (client, session) ?grace enter cleanup =
        match
          E.Program.with_ ?grace client ~session ~program:"/bin/cat" []
            (fun _ ->
              Eio.Promise.resolve enter ();
              Fun.protect Eio.Fiber.await_cancel ~finally:cleanup)
        with
        | Ok () | Error _ -> failwith "scope ignored cancellation"
      in
      let close (client, _) = get (E.Client.close client) in
      let crossed () =
        let first, enter_first = Eio.Promise.create () in
        let second, enter_second = Eio.Promise.create () in
        let entered () =
          Eio.Promise.await first;
          Eio.Promise.await second
        in
        let before = Unix.gettimeofday () in
        Eio.Fiber.first
          (fun () ->
            Eio.Fiber.both
              (fun () -> cancelled one enter_first (fun () -> close two))
              (fun () -> cancelled two enter_second (fun () -> close one)))
          entered;
        assert (Unix.gettimeofday () -. before < 6.)
      in
      (* The cleanup of a cancelled scope takes longer than a close waits. A
         close that began later gives up with the first. *)
      let twice () =
        let entered, enter = Eio.Promise.create () in
        let ended, end_ = Eio.Promise.create () in
        let closed_after seconds =
          Eio_unix.sleep seconds;
          close five;
          Unix.gettimeofday ()
        in
        Eio.Fiber.both
          (fun () ->
            Eio.Fiber.first
              (fun () ->
                cancelled five enter (fun () ->
                    Eio.Cancel.protect (fun () -> Eio.Promise.await ended)))
              (fun () -> Eio.Promise.await entered))
          (fun () ->
            Eio.Promise.await entered;
            let first, second =
              Eio.Fiber.pair
                (fun () -> closed_after 0.)
                (fun () -> closed_after 3.)
            in
            Eio.Promise.resolve end_ ();
            assert (second -. first < 1.5))
      in
      (* Beside a stop with a long grace, and a scope with a short one that the
         close waits for as well. *)
      let stopped () =
        let client, session = three in
        let ready = Filename.concat root "ready" in
        let program =
          get
            (E.Program.start client ~session ~program:"/bin/sh"
               [ "-c"; "trap '' TERM; : >\"$1\"; exec sleep 20"; "sh"; ready ])
        in
        while not (Sys.file_exists ready) do
          Eio_unix.sleep 0.01
        done;
        let entered, enter = Eio.Promise.create () in
        let ended, end_ = Eio.Promise.create () in
        Eio.Fiber.both
          (fun () ->
            Eio.Fiber.first
              (fun () ->
                cancelled three ~grace:0.05 enter (fun () ->
                    Eio.Cancel.protect (fun () ->
                        ignore (Eio.Promise.await ended))))
              (fun () -> Eio.Promise.await entered))
          (fun () ->
            Eio.Promise.await entered;
            Eio.Fiber.both
              (fun () ->
                Eio.Promise.resolve end_ (E.Program.stop ~grace:4.5 program))
              (fun () -> close three));
        Eio.Promise.await ended
      in
      (* The stand-in for tmux slows each look at a pane, and every stop looks
         several times. Together they take longer than the limit of one. *)
      let many = 32 in
      let crowded () =
        let client, session = four in
        let programs =
          List.init many (fun _ ->
              get (E.Program.start client ~session ~program:"/bin/cat" []))
        in
        let before = Unix.gettimeofday () in
        let exits, () =
          Eio.Fiber.pair
            (fun () -> Eio.Fiber.List.map E.Program.stop programs)
            (fun () -> close four)
        in
        assert (Unix.gettimeofday () -. before > 4.2);
        List.length (List.filter Result.is_ok exits)
      in
      let (), (exit, ended) =
        Eio.Fiber.pair
          (fun () -> Eio.Fiber.both crossed twice)
          (fun () -> Eio.Fiber.pair stopped crowded)
      in
      print_endline "cancelled scopes that close each other's client: both end";
      print_endline "a second close: ends with the first";
      report "stop beside a close, with a long grace" (get exit);
      Printf.printf "%d slow stops beside a close: %d exits\n%!" many ended);
  (* A close that gives up leaves the pane. *)
  let left =
    List.tl (Iarray.to_list (Snapshot.panes (get (E.Client.capture client))))
  in
  assert (List.length left <= 3);
  List.iter
    (fun pane ->
      get (E.Client.run client (Operations.kill_pane (Pane.target pane))))
    left

(* More scopes than the client admits commands, and all end together. *)
let crowd client =
  let count = 100 in
  let session = first_session (fun () -> E.Client.capture client) in
  let left ~cancelled =
    let started = Array.init (count + 1) (fun _ -> Eio.Promise.create ()) in
    let turn index = Eio.Promise.await (fst started.(index))
    and next index = Eio.Promise.resolve (snd started.(index)) () in
    next 0;
    Eio.Fiber.first
      (fun () ->
        Eio.Fiber.all
          (List.init count (fun index () ->
               turn index;
               get
                 (E.Program.with_ client ~session ~program:"/bin/cat" []
                    (fun _ ->
                      next (index + 1);
                      if cancelled then Eio.Fiber.await_cancel ()
                      else turn count)))))
      (fun () ->
        turn count;
        if not cancelled then Eio.Fiber.await_cancel ());
    Iarray.length (Snapshot.panes (get (E.Client.capture client))) - 1
  in
  Printf.printf "panes left by %d scopes that returned together: %d\n%!" count
    (left ~cancelled:false);
  Printf.printf "panes left by %d scopes cancelled together: %d\n%!" count
    (left ~cancelled:true)

let () =
  let binary = Sys.argv.(1) and socket = Sys.argv.(2) in
  let endpoint =
    if Filename.is_relative socket then Endpoint.named_socket socket
    else Endpoint.socket_path socket
  in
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
    | "last" ->
        let snapshot = get (backend.run (Operations.capture ())) in
        let session = Session.target (Iarray.get (Snapshot.sessions snapshot) 0)
        and other = Pane.target (Iarray.get (Snapshot.panes snapshot) 0) in
        let program =
          get (backend.start ~session ~program:"/bin/sh" [ "-c"; "exit 7" ])
        in
        get (backend.run (Operations.kill_pane other));
        report "in the daemon's last pane, wait" (get (backend.wait program));
        report "in the daemon's last pane, stop" (get (backend.stop program))
    | "kept" ->
        (* An alias keeps the daemon from removing the pane, and a job detaches
           this client as it waits for that. *)
        let other arguments = other ~binary ~socket arguments in
        let session =
          first_session (fun () -> backend.run (Operations.capture ()))
        in
        let program = get (backend.start ~session ~program:"/bin/cat" []) in
        let id = Pane.Id.to_string (Pane.Target.id (backend.pane program)) in
        other
          [
            "run-shell";
            "-b";
            Printf.sprintf
              "until [ \"$('%s' -S '%s' display-message -p -t %s \
               '##{pane_dead}')\" = 1 ]; do sleep 0.02; done; sleep 0.3; '%s' \
               -S '%s' detach-client -s '%s'"
              binary socket id binary socket
              (Session.Id.to_string (Session.Target.id session));
          ];
        other
          [
            "set-option";
            "-s";
            "command-alias[100]";
            "run-shell=run-shell -d 60";
          ];
        (match backend.stop program with
        | Ok _ -> failwith "stop returned an exit, yet the pane stays"
        | Error (Error.Outcome_unknown _ | Error.Disconnected _ | Error.Closed)
          ->
            print_endline "detached before the pane is gone: no exit"
        | Error error -> failwith (Format.asprintf "%a" Error.pp error));
        other [ "kill-pane"; "-t"; id ];
        other [ "set-option"; "-su"; "command-alias[100]" ]
    | "printed" ->
        let session =
          first_session (fun () -> backend.run (Operations.capture ()))
        in
        let program = get (backend.start ~session ~program:"/bin/cat" []) in
        report "before a hook prints" (get (backend.stop program))
    | "respawned" -> respawned backend ~binary ~socket
    | "hooked" -> hooked backend ~binary ~socket
    | "emptied" -> emptied backend ~binary ~socket
    | "piped" -> piped backend ~binary ~socket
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
      connecting ~timeout:5. ~binary endpoint (interrupted ~socket ~root)
  | "eio", "queued" -> connecting ~binary endpoint queued
  | "eio", "limited" -> connecting ~timeout:0.5 ~binary endpoint (limited ~root)
  | "eio", "crowd" -> eio ~binary endpoint crowd
  | "unix", _ ->
      unix ~binary endpoint (fun client ->
          exercise
            {
              run = (fun command -> U.Client.run client command);
              submit =
                (fun command ->
                  Result.map ignore (U.Client.submit client command));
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
              submit =
                (fun command ->
                  Result.map ignore (E.Client.submit client command));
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
