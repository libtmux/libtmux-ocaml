(* docs:begin run *)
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
(* docs:end run *)

let () =
  let binary = if Array.length Sys.argv = 2 then Sys.argv.(1) else "tmux" in
  get
    (Libtmux_unix.with_private_daemon ~binary ~session:"program-demo"
       (fun endpoint ->
         let client = get (Client.connect ~binary endpoint) in
         Fun.protect
           ~finally:(fun () -> get (Client.close client))
           (fun () ->
             let session =
               Iarray.get (Snapshot.sessions (get (Client.capture client))) 0
             in
             match run client (Session.target session) with
             | Ok (Libtmux.Program.Exited status, line) ->
                 Printf.printf "screen: %s\nexit status: %d\n" line status
             | Ok (Libtmux.Program.Signaled _, _) ->
                 failwith "the program was killed"
             | Error (Error.Unsupported_version version) ->
                 Printf.printf "tmux %s cannot run a program: needs 3.7\n"
                   version
             | Error error -> fail error)))
