open Libtmux
module Cleanup = Libtmux_unix.Cleanup
module Cleanup_internal = Libtmux_unix__Cleanup
module Io = Libtmux_unix__Runtime_io
module C = Libtmux_unix__Connection
module Engine = Libtmux_unix__Engine
module Linux = Libtmux_unix__Linux
module Rendered = Captured_text
module Streaming = Libtmux_unix__Streaming

let protect f =
  try Io.protect f
  with Eio.Io _ as exn -> Error (Error.Disconnected (Printexc.to_string exn))

module Terminal = struct
  let attach_current ?(cleanup = Cleanup.create ()) ?(binary = "tmux")
      ?(read_only = false) ?(update_environment = false) ?stdin ?stdout ?stderr
      ~process_mgr endpoint ~session =
    protect (fun () ->
        Cleanup_internal.check cleanup;
        let module Terminal = Libtmux_unix__Terminal in
        let arguments =
          Terminal.arguments ~binary ~read_only ~update_environment endpoint
            session
        in
        Eio.Fiber.check ();
        Eio.Switch.run (fun sw ->
            let env =
              Eio.Process.environment process_mgr
              |> Eio.Process.Env.override
                   [ ("TMUX", None); ("TMUX_PANE", None) ]
            in
            let process =
              Owned_process.spawn ~cleanup ~sw ~process_mgr ?stdin ?stdout
                ?stderr ~env arguments
            in
            Cleanup_internal.protect ~finally:process.stop (fun () ->
                match process.await () with
                | `Exited code -> Terminal.exited code
                | `Signaled signal -> Terminal.signaled signal)))
end

module Operation = struct
  type 'a t = { inner : 'a Engine.operation; changed : Eio.Condition.t }

  type cleanup_receipt = Engine.cleanup_receipt = {
    cause : Error.t;
    owned_buffers : string list;
    created : Created.t list;
  }

  type 'a state = 'a Engine.state =
    | Queued
    | Not_started
    | Written
    | Acknowledged
    | Finished of ('a, Error.t) result
    | Outcome_unknown of cleanup_receipt

  let id op = Engine.id op.inner
  let inspect op = protect (fun () -> Engine.inspect op.inner)
  let cancel op = protect (fun () -> Engine.cancel op.inner)

  let await_stage op stage =
    protect (fun () ->
        C.owner op.inner.client.connection;
        let rec wait () =
          Eio.Fiber.check ();
          let state = Engine.inspect op.inner in
          match (state, stage) with
          | Queued, _ | Written, `Acknowledged ->
              Eio.Condition.await_no_mutex op.changed;
              wait ()
          | _ -> state
        in
        wait ())
end

module Subscription = struct
  type t = {
    inner : Streaming.subscription;
    changed : Eio.Condition.t;
    sleep : float -> unit;
  }

  let poll sub = protect (fun () -> Streaming.poll sub.inner)

  let close sub =
    protect (fun () -> Eio.Cancel.protect (fun () -> Streaming.close sub.inner))

  let next ?(timeout = 1.) sub =
    try
      protect (fun () ->
          C.owner sub.inner.manager.connection;
          if (not (Float.is_finite timeout)) || timeout <= 0. then
            Io.fail
              (Error.Invalid_input
                 "subscription timeout must be finite and positive");
          Eio.Fiber.first
            (fun () ->
              let rec wait () =
                Eio.Fiber.check ();
                match Streaming.poll sub.inner with
                | Some event -> Some event
                | None when not sub.inner.active -> None
                | None ->
                    Eio.Condition.await_no_mutex sub.changed;
                    wait ()
              in
              wait ())
            (fun () ->
              sub.sleep timeout;
              Io.fail Error.Deadline_exceeded))
    with Eio.Cancel.Cancelled _ as exn ->
      let bt = Printexc.get_raw_backtrace () in
      Cleanup_internal.protect
        ~finally:(fun () ->
          Eio.Cancel.protect (fun () -> Streaming.close sub.inner))
        (fun () -> Printexc.raise_with_backtrace exn bt)

  let wait_for_bytes ?(timeout = 1.) sub ~text =
    Streaming.wait_for_bytes ~timeout sub.inner ~text ~next:(fun timeout ->
        next ~timeout sub)
end

(* The switch a client runs on. It ends when the client closes or the caller's
   switch ends. Either one first gives the program calls that still need the
   client the time to end a program. *)
module Lifetime = struct
  type phase =
    (* The call starts or ends its program. *)
    | Working
    (* The caller's function runs, in this context. *)
    | Body of Eio.Cancel.t
    (* That function closes the client. *)
    | Closing

  type call = {
    (* The longest this call can take to end its program, in seconds. *)
    limit : float;
    mutable phase : phase;
  }

  type t = {
    switch : Eio.Switch.t;
    sleep : float -> unit;
    finish : unit Eio.Promise.u;
    mutable calls : call list;
    mutable draining : bool;
    (* Counts the exchanges and the calls that ended. *)
    mutable progress : int;
    changed : Eio.Condition.t;
  }

  (* The calls whose function the fiber runs in. *)
  let enclosing : call list Eio.Fiber.key = Eio.Fiber.create_key ()
  let finish t = Eio.Promise.resolve t.finish ()

  let progress t =
    t.progress <- t.progress + 1;
    Eio.Condition.broadcast t.changed

  let enter t call phase =
    call.phase <- phase;
    progress t

  (* A function that was not cancelled may run for any time, so nothing waits
     for it. *)
  let needed call =
    match call.phase with
    | Working -> true
    | Body context -> Option.is_some (Eio.Cancel.get_error context)
    | Closing -> false

  (* Wait for the calls that are ending. Two scopes that close each other's
     client would wait for ever, and a scope's own cleanup can take any time, so
     give up once nothing has ended for as long as one call can take. Many calls
     take turns, and together need longer than that. *)
  let rec await_calls t =
    match List.filter needed t.calls with
    | [] -> ()
    | calls ->
        let limit =
          List.fold_left (fun limit call -> Float.max limit call.limit) 0. calls
        in
        let seen = t.progress in
        let moved =
          Eio.Fiber.first
            (fun () ->
              while t.progress = seen do
                Eio.Condition.await_no_mutex t.changed
              done;
              true)
            (fun () ->
              t.sleep limit;
              false)
        in
        if moved then await_calls t

  (* Take no new commands but those that end a program, and wait for the calls
     that are ending, except those that wait for this. *)
  let drain t =
    t.draining <- true;
    let around = Option.value (Eio.Fiber.get enclosing) ~default:[] in
    List.iter
      (fun call -> if List.memq call around then enter t call Closing)
      t.calls;
    await_calls t

  let create ~sw ~mono_clock =
    Eio.Switch.check sw;
    let opened, publish = Eio.Promise.create () in
    let finished, finish = Eio.Promise.create () in
    let ended, end_ = Eio.Promise.create () in
    let run () =
      Eio.Switch.run (fun switch ->
          let t =
            {
              switch;
              sleep = Eio.Time.Mono.sleep mono_clock;
              finish;
              calls = [];
              draining = false;
              progress = 0;
              changed = Eio.Condition.create ();
            }
          in
          Eio.Promise.resolve publish t;
          Eio.Fiber.first
            (fun () -> Eio.Promise.await finished)
            (fun () ->
              Eio.Promise.await ended;
              drain t))
    in
    Eio.Fiber.fork_daemon ~sw (fun () ->
        (try
           Eio.Fiber.both
             (fun () -> Eio.Cancel.protect run)
             (fun () ->
               try Eio.Promise.await finished
               with Eio.Cancel.Cancelled _ -> Eio.Promise.resolve end_ ())
         with Eio.Cancel.Cancelled _ -> ());
        `Stop_daemon);
    Eio.Promise.await opened

  let during t ~limit f =
    let call = { limit; phase = Working } in
    t.calls <- call :: t.calls;
    Fun.protect
      ~finally:(fun () ->
        t.calls <- List.filter (( != ) call) t.calls;
        progress t)
      (fun () -> f call)

  let run_body t call f =
    let outer = Option.value (Eio.Fiber.get enclosing) ~default:[] in
    Eio.Fiber.with_binding enclosing (call :: outer) (fun () ->
        Eio.Cancel.sub (fun context ->
            enter t call (Body context);
            Fun.protect ~finally:(fun () -> enter t call Working) f))
end

module Client = struct
  type t = {
    engine : Engine.t;
    lifetime : Lifetime.t;
    changed : Eio.Condition.t;
    streams : Streaming.t;
    pending_streams : Streaming.lane Queue.t;
    sleep : float -> unit;
    mutable contexts : Eio.Cancel.t list;
    mutable closing : bool;
    closed : (unit, exn * Printexc.raw_backtrace) result Eio.Promise.t;
    finish_close : (unit, exn * Printexc.raw_backtrace) result Eio.Promise.u;
    mutable release : Eio.Switch.hook;
  }

  exception Client_closed

  let close_exn ?(cause = Error.Closed) t =
    C.owner t.engine.connection;
    Eio.Cancel.protect (fun () ->
        if not t.closing then (
          t.closing <- true;
          let report = t.engine.connection.lane.io.cleanup in
          let result =
            try
              (* Cleanup can yield to a cancelled operation worker. Retain the
                 initiating cause before that worker can finish the handle. *)
              Engine.retire ~cause t.engine;
              Cleanup_internal.run
                (List.map
                   (fun context () ->
                     Cleanup_internal.step report Cancel_workers (fun () ->
                         Eio.Cancel.cancel context Client_closed))
                   t.contexts
                @ [
                    (fun () ->
                      let reason =
                        match cause with
                        | Error.Closed -> Output.Client_closed
                        | error -> Output.Transport_error error
                      in
                      Streaming.close_all t.streams reason);
                    (fun () -> Engine.close ~cause t.engine);
                    (fun () ->
                      Cleanup_internal.step report Release_hook (fun () ->
                          Eio.Switch.remove_hook t.release));
                    (fun () ->
                      Cleanup_internal.step report Notify_waiters (fun () ->
                          Eio.Condition.broadcast t.changed));
                  ]);
              Ok ()
            with exn -> Error (exn, Printexc.get_raw_backtrace ())
          in
          Eio.Promise.resolve t.finish_close result;
          Lifetime.finish t.lifetime);
        Cleanup_internal.get (Eio.Promise.await t.closed))

  let close t =
    protect (fun () ->
        C.owner t.engine.connection;
        Eio.Cancel.protect (fun () ->
            Eio.Fiber.first
              (fun () -> Lifetime.drain t.lifetime)
              (* Another close, or a failure, was faster. *)
              (fun () -> ignore (Eio.Promise.await t.closed)));
        Cleanup_internal.protect
          ~finally:(fun () ->
            Eio.Cancel.protect (fun () ->
                while t.contexts <> [] do
                  Eio.Condition.await_no_mutex t.changed
                done))
          (fun () -> close_exn t))

  let cleanup t = t.engine.connection.lane.io.cleanup
  let source t = t.engine.connection.source
  let version t = t.engine.connection.version

  let check_admission ?(slot = true) t =
    C.owner t.engine.connection;
    if t.closing || (slot && t.lifetime.draining) then Io.fail Error.Closed

  let worker ~sw t f =
    Eio.Fiber.fork_daemon ~sw (fun () ->
        (try
           Eio.Cancel.sub (fun context ->
               t.contexts <- context :: t.contexts;
               Fun.protect
                 ~finally:(fun () ->
                   t.contexts <- List.filter (( != ) context) t.contexts;
                   Eio.Condition.broadcast t.changed)
                 f)
         with
        | Eio.Cancel.Cancelled _ as exn -> (
            let bt = Printexc.get_raw_backtrace () in
            try
              Cleanup_internal.protect
                ~finally:(fun () -> close_exn t)
                (fun () -> Printexc.raise_with_backtrace exn bt)
            with Eio.Cancel.Cancelled _ -> ())
        | exn ->
            let bt = Printexc.get_raw_backtrace () in
            Cleanup_internal.protect
              ~finally:(fun () -> close_exn t)
              (fun () -> Printexc.raise_with_backtrace exn bt));
        `Stop_daemon)

  let idle_events t =
    let lane = t.engine.connection.lane in
    while not (Queue.is_empty lane.events) do
      match Queue.take lane.events with
      | C.P.Notification text when not (String.starts_with ~prefix:"%exit" text)
        ->
          ()
      | _ ->
          Io.fail
            (Error.Disconnected "unexpected data on idle primary connection")
    done

  let of_connection (lifetime : Lifetime.t) ~mono_clock connection =
    let sw = lifetime.switch in
    let changed = Eio.Condition.create () in
    let closed, finish_close = Eio.Promise.create () in
    let t =
      {
        engine =
          Engine.create
            ~changed:(fun () -> Eio.Condition.broadcast changed)
            connection;
        lifetime;
        changed;
        streams =
          Streaming.create
            ~changed:(fun () -> Eio.Condition.broadcast changed)
            connection;
        pending_streams = Queue.create ();
        sleep = (fun seconds -> Eio.Time.Mono.sleep mono_clock seconds);
        contexts = [];
        closing = false;
        closed;
        finish_close;
        release = Eio.Switch.null_hook;
      }
    in
    t.streams.make_serial <-
      (fun () ->
        let mutex = Eio.Mutex.create () in
        { Streaming.run = (fun f -> Eio.Mutex.use_rw ~protect:false mutex f) });
    t.streams.started <-
      (fun lane ->
        Queue.add lane t.pending_streams;
        Eio.Condition.broadcast changed);
    t.release <- Eio.Switch.on_release_cancellable sw (fun () -> close_exn t);
    worker ~sw t (fun () ->
        Eio_unix.await_readable connection.pidfd;
        (* [kill_server] expects this exit and closes the client itself. *)
        if not connection.exit_expected then
          close_exn ~cause:(Error.Disconnected "bound daemon exited") t);
    worker ~sw t (fun () ->
        let rec pump () =
          if not t.closing then (
            idle_events t;
            while not (Queue.is_empty t.pending_streams) do
              let lane = Queue.take t.pending_streams in
              if not lane.retired then
                worker ~sw t (fun () ->
                    let rec read () =
                      if not lane.retired then (
                        Streaming.poll_lane lane;
                        if not lane.retired then (
                          lane.control.process.await (fun () ->
                              Eio.Fiber.first
                                (fun () ->
                                  Eio_unix.await_readable
                                    lane.control.process.output)
                                (fun () ->
                                  Eio_unix.await_readable
                                    lane.control.process.error));
                          read ()))
                    in
                    match protect read with
                    | Ok () -> ()
                    | Error error ->
                        Streaming.retire lane (Output.Transport_error error))
            done;
            if t.lifetime.draining then Engine.withdraw t.engine;
            match Engine.take t.engine with
            | Some (Engine.Pack op as job) ->
                (match op.request with
                | Command command -> (
                    match Command.view command with
                    | Wait_for _ -> worker ~sw t (fun () -> Engine.run job)
                    | _ -> Engine.run job)
                | Program _ -> Engine.run job);
                Lifetime.progress t.lifetime;
                if connection.closed then close_exn t else pump ()
            | None ->
                Eio.Fiber.first
                  (fun () -> Eio.Condition.await_no_mutex changed)
                  (fun () ->
                    connection.lane.process.await (fun () ->
                        Eio_unix.await_readable connection.lane.process.output);
                    let bytes =
                      Io.read connection.lane.io connection.lane.process
                        ~pidfd:(Some connection.pidfd)
                        ~deadline:(Linux.now () +. connection.timeout)
                    in
                    let events =
                      Io.protocol (C.P.Framer.feed connection.lane.framer bytes)
                    in
                    List.iter
                      (fun event -> Queue.add event connection.lane.events)
                      events);
                pump ())
        in
        match protect pump with
        | Ok () -> ()
        | Error error -> close_exn ~cause:error t);
    t

  (* [connect] returns a connection, and what else it learnt. *)
  let establish ~cleanup ~sw ~process_mgr ~mono_clock connect =
    let lifetime = Lifetime.create ~sw ~mono_clock in
    match
      connect
        ~io:
          (Runtime.create ~cleanup ~sw:lifetime.switch ~process_mgr ~mono_clock)
    with
    | connection, learnt ->
        (of_connection lifetime ~mono_clock connection, learnt)
    | exception exn ->
        let bt = Printexc.get_raw_backtrace () in
        Lifetime.finish lifetime;
        Printexc.raise_with_backtrace exn bt

  let connect ?(cleanup = Cleanup.create ()) ?(binary = "tmux") ?timeout ~sw
      ~process_mgr ~mono_clock endpoint =
    protect (fun () ->
        fst
          (establish ~cleanup ~sw ~process_mgr ~mono_clock (fun ~io ->
               (C.connect ?timeout ~io ~binary endpoint, ()))))

  let submit_request ?slot t request =
    protect (fun () ->
        check_admission ?slot t;
        let inner = Engine.submit ?slot t.engine request in
        Operation.{ inner; changed = t.changed })

  let submit t command = submit_request t (Command command)

  (* [persist] says what becomes of the command when the waiter is cancelled, and
     whether its result is still waited for. *)
  let await_or ~persist op =
    let rec wait () =
      Eio.Fiber.check ();
      match Engine.result op.Operation.inner with
      | Some result -> Io.get result
      | None ->
          Eio.Condition.await_no_mutex op.changed;
          wait ()
    in
    protect (fun () ->
        C.owner op.inner.client.connection;
        try wait ()
        with Eio.Cancel.Cancelled _ as exn ->
          if persist op.inner then Eio.Cancel.protect wait else raise exn)

  let await op =
    await_or op ~persist:(fun op ->
        Engine.cancel op;
        false)

  let run t command = Result.bind (submit t command) await

  let subscribe ?session ?capacity_bytes ?capacity_events t pane =
    protect (fun () ->
        check_admission t;
        let inner =
          Streaming.subscribe ?session ?capacity_bytes ?capacity_events
            t.streams pane
        in
        Subscription.{ inner; changed = t.changed; sleep = t.sleep })

  let capture t = run t (Operations.capture ())

  include Generated_operations.Make (struct
    type nonrec t = t

    let run = run
  end)

  let capture_text ?scratch_dir t pane ~start ~end_ =
    run t (Operations.capture_text ?scratch_dir pane ~start ~end_)

  let wait_for_text ?(timeout = 1.) ?scratch_dir t pane ~text =
    protect (fun () ->
        Libtmux_unix__Observation_wait.rendered ~connection:t.engine.connection
          ~capture:(fun () -> capture t)
          ~capture_text:(fun pane ->
            capture_text ?scratch_dir t pane ~start:0
              ~end_:(Pane.height pane - 1))
          ~subscribe:(subscribe t)
          ~next:(fun timeout sub -> Subscription.next ~timeout sub)
          ~poll:Subscription.poll ~close:Subscription.close ~timeout pane ~text)
end

module Program = struct
  module Runner = Libtmux_unix__Program_runner

  type t = { client : Client.t; owned : Runner.t }

  let backend (client : Client.t) =
    let connection = client.engine.connection in
    let pause step ~read ~seconds =
      let pause () =
        Eio.Fiber.any
          ((fun () -> client.sleep seconds)
           (* The exit of the daemon closes the client too. Its descriptor is no
             sign of either: closing one wakes nobody on Eio's linux loop. *)
          :: (fun () -> ignore (Eio.Promise.await client.closed))
          :: List.map (fun fd () -> Eio_unix.await_readable fd) read)
      in
      match step with
      | Runner.Removing -> Eio.Cancel.protect pause
      | Reading | Starting | Stopping -> pause ()
    in
    let perform step request =
      match
        Result.bind
          (Client.submit_request ~slot:(Runner.takes_slot step) client request)
          (match step with
          | Runner.Reading | Stopping -> Client.await
          | Starting ->
              Client.await_or ~persist:(fun op ->
                  Engine.cancel op;
                  match Engine.inspect op with
                  | Not_started -> false
                  | _ -> true)
          | Removing ->
              Client.await_or ~persist:(fun op ->
                  Engine.hasten op;
                  true))
      with
      (* Only a close withdraws the command of a caller that still waits. *)
      | Error Error.Not_started -> Error Error.Closed
      | result -> result
    in
    Runner.
      {
        step = Reading;
        run = perform;
        check =
          (fun () ->
            Eio.Fiber.check ();
            Client.check_admission client);
        pause;
        sleep =
          (fun seconds -> Eio.Cancel.protect (fun () -> client.sleep seconds));
        hold = C.hold connection;
        let_go = C.let_go connection;
        version = connection.version;
        timeout = connection.timeout;
      }

  (* Keep the client open until [f] has cleaned up. Without an exchange that
     takes [grace] at most, and an exchange takes one timeout at most. The rest
     of the limit is for what the function of a cancelled scope still does. *)
  let during ?(grace = 0.) (client : Client.t) f =
    protect (fun () ->
        C.owner client.engine.connection;
        let limit = grace +. (8. *. client.engine.connection.timeout) in
        Lifetime.during client.lifetime ~limit f)

  let start ?cwd ?environment client ~session ~program args =
    during client (fun _ ->
        {
          client;
          owned =
            Runner.start (backend client) ?cwd ?environment ~session ~program
              args;
        })

  let pane t = Runner.pane t.owned
  let window t = Runner.window t.owned

  let wait ?(timeout = 1.) t =
    protect (fun () -> Runner.wait (backend t.client) ~timeout t.owned)

  let screen ?scratch_dir t =
    protect (fun () -> Runner.screen (backend t.client) ?scratch_dir t.owned)

  let stop ?(grace = Io.shutdown_grace) t =
    during ~grace t.client (fun _ ->
        Runner.stop (backend t.client) ~grace t.owned)

  let with_ ?cwd ?environment ?(grace = Io.shutdown_grace) client ~session
      ~program args f =
    during ~grace client (fun call ->
        Runner.with_ (backend client) ?cwd ?environment ~grace ~session ~program
          args (fun owned ->
            Lifetime.run_body client.lifetime call (fun () ->
                f { client; owned })))
end

module Workspace = struct
  module X = Libtmux_workspace.Execution
  module P = Libtmux_workspace.Plan
  module R = Libtmux_unix__Workspace_runner

  type t = {
    journal : X.t;
    owner : Domain.id;
    current : Client.t option ref;
    owned : bool;
    mutable busy : bool;
    mutable closed : bool;
  }

  let owner t = if Domain.self () <> t.owner then Io.fail Error.Wrong_domain

  let describe (client : Client.t) : R.client =
    {
      source = Client.source client;
      version = Client.version client;
      capture = (fun () -> Client.capture client);
      submit =
        (fun command ->
          Result.map
            (fun operation ->
              R.
                {
                  await = (fun () -> Client.await operation);
                  observe = R.observe operation.Operation.inner;
                })
            (Client.submit client command));
    }

  let create ?client ~owned ~bootstrap ~sleep plan =
    let current = ref client in
    let protect_cleanup f =
      Eio.Cancel.protect (fun () ->
          Eio.Fiber.first
            (fun () -> protect f)
            (fun () ->
              sleep 0.5;
              Error Error.Deadline_exceeded))
    in
    let bootstrap receipt config =
      Result.map
        (fun (client, created) ->
          current := Some client;
          (describe client, created))
        (bootstrap receipt config)
    in
    let executor =
      R.create
        ~client:(Option.map describe client)
        ~bootstrap ~protect:protect_cleanup
    in
    Result.map
      (fun journal ->
        {
          journal;
          owner = Domain.self ();
          current;
          owned;
          busy = false;
          closed = false;
        })
      (X.create ~operation_id:(Linux.nonce ()) ~executor plan)

  let submit client plan =
    create ~client ~owned:false ~sleep:client.Client.sleep
      ~bootstrap:(fun _ _ -> Error Error.Stale_target)
      plan

  let submit_bootstrap ?(cleanup = Cleanup.create ()) ?(binary = "tmux")
      ?config_file ?timeout ~sw ~process_mgr ~mono_clock plan =
    if Option.is_some (P.source plan) then Error Error.Stale_target
    else
      let bootstrap receipt config =
        protect (fun () ->
            let first =
              Iarray.get (Libtmux_workspace.Config.windows config) 0
            in
            let width, height = Libtmux_workspace.Config.dimensions config in
            Client.establish ~cleanup ~sw ~process_mgr ~mono_clock (fun ~io ->
                Libtmux_unix__Bootstrap.start receipt ?timeout ?config_file ~io
                  ~binary ~endpoint:(P.endpoint plan)
                  ~name:(Libtmux_workspace.Config.session config)
                  ~window_name:first.name ~spawn:(List.hd first.panes).spawn
                  ~width ~height ()))
      in
      create ~owned:true ~bootstrap
        ~sleep:(fun duration -> Eio.Time.Mono.sleep mono_clock duration)
        plan

  let inspect t =
    protect (fun () ->
        owner t;
        X.inspect t.journal)

  let await ?compensate_on_failure t =
    protect (fun () ->
        owner t;
        if t.closed then Io.fail Error.Closed;
        if t.busy then Io.fail Error.Busy;
        t.busy <- true;
        Fun.protect
          ~finally:(fun () -> t.busy <- false)
          (fun () -> X.await ?compensate_on_failure t.journal))

  let client t = !(t.current)

  let close t =
    protect (fun () ->
        owner t;
        if t.busy then Io.fail Error.Busy;
        if not t.closed then (
          if t.owned then
            Option.iter
              (fun client -> Io.get (Client.close client))
              !(t.current);
          t.closed <- true))
end

let with_private_daemon ?(cleanup = Cleanup.create ()) ?(binary = "tmux")
    ?config_file ?root ?session ?timeout ~process_mgr ~mono_clock use =
  protect (fun () ->
      Eio.Switch.run (fun sw ->
          Libtmux_unix__Private_daemon.run
            ~io:(Runtime.create ~cleanup ~sw ~process_mgr ~mono_clock)
            ~finalize:Eio.Cancel.protect ~binary ?config_file ?root ?session
            ?timeout use))
