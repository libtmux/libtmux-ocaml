(* A stand-in for the tmux binary in the outer tests and the benchmark
   drivers, started in place of tmux by the library or the CLI under test.
   Environment variables choose what it does:

   - [LIBTMUX_STANDIN_REPLY] set: print its value and exit 0, whatever the
     arguments. Nothing else runs.
   - Otherwise [LIBTMUX_STANDIN_TMUX] names the real tmux, which the stand-in
     runs with the same arguments. [LIBTMUX_STANDIN_CONFIG] adds [-f FILE]
     before them. [LIBTMUX_STANDIN_AUDIT] names a file that first receives the
     arguments as one space-separated line. [LIBTMUX_STANDIN_LAUNCHES] names a
     file that first receives this process's ID, which the real tmux keeps.
     [LIBTMUX_STANDIN_VERSION] makes a control client report that release: the
     stand-in stays between the caller and the real tmux and rewrites the
     version in each [PID|VERSION=] identity reply. [LIBTMUX_STANDIN_HOLD]
     names a directory: the stand-in holds back a reply that names a new pane
     until the file [created] is there, and one that reports a running program
     until the file [running] is. [LIBTMUX_STANDIN_SLOW] is a number of
     seconds: the stand-in passes every report of a program on that late.
     [LIBTMUX_STANDIN_CUT] set: it cuts the end off a reply that names a new
     pane, as tmux does when it runs out of time. *)

let append path line =
  let channel =
    open_out_gen [ Open_wronly; Open_append; Open_creat ] 0o600 path
  in
  output_string channel line;
  close_out channel

let record variable line =
  Option.iter (fun path -> append path line) (Sys.getenv_opt variable)

let identity_as version line =
  match String.split_on_char '|' line with
  | [ pid; reported ]
    when pid <> ""
         && String.for_all (fun c -> c >= '0' && c <= '9') pid
         && String.ends_with ~suffix:"=" reported ->
      pid ^ "|" ^ version ^ "="
  | _ -> line

let names_pane line =
  match String.split_on_char '|' line with
  | [ _; window; pane; _; _ ] ->
      String.starts_with ~prefix:"@" window
      && String.starts_with ~prefix:"\\%" pane
  | _ -> false

let hold_back directory line =
  let until name =
    while not (Sys.file_exists (Filename.concat directory name)) do
      Unix.sleepf 0.01
    done
  in
  if names_pane line then until "created"
  else
    match String.split_on_char '|' line with
    (* A report with the start command, which a placeholder is not asked for. *)
    | [ "0"; ""; ""; _; _; _; _; _ ] -> until "running"
    | _ -> ()

let slow_down seconds line =
  match String.split_on_char '|' line with
  | ("0" | "1") :: _ :: _ :: _ -> Unix.sleepf seconds
  | _ -> ()

let relay ~version ~hold ~slow ~cut real arguments =
  let reader, writer = Unix.pipe ~cloexec:true () in
  let child =
    Unix.create_process real (Array.of_list arguments) Unix.stdin writer
      Unix.stderr
  in
  (* The real client ends with this process. Left behind with output that nobody
     reads, it keeps the daemon from exiting. *)
  let leave _ =
    Unix.kill child Sys.sigkill;
    Unix._exit 1
  in
  List.iter
    (fun signal -> Sys.set_signal signal (Signal_handle leave))
    [ Sys.sigterm; Sys.sigpipe ];
  Unix.close writer;
  let replies = Unix.in_channel_of_descr reader in
  (try
     while true do
       let line = input_line replies in
       Option.iter (fun directory -> hold_back directory line) hold;
       Option.iter (fun seconds -> slow_down seconds line) slow;
       let line =
         if cut && names_pane line then
           String.sub line 0 (String.length line - 1)
         else line
       in
       print_endline
         (Option.fold version ~none:line ~some:(fun version ->
              identity_as version line))
     done
   with End_of_file -> ());
  match Unix.waitpid [] child with
  | _, Unix.WEXITED status -> exit status
  | _, (Unix.WSIGNALED _ | Unix.WSTOPPED _) -> exit 1

let () =
  let arguments = List.tl (Array.to_list Sys.argv) in
  match
    ( Sys.getenv_opt "LIBTMUX_STANDIN_REPLY",
      Sys.getenv_opt "LIBTMUX_STANDIN_TMUX" )
  with
  | Some reply, _ -> print_endline reply
  | None, Some real ->
      record "LIBTMUX_STANDIN_AUDIT" (String.concat " " arguments ^ "\n");
      record "LIBTMUX_STANDIN_LAUNCHES" (string_of_int (Unix.getpid ()) ^ "\n");
      let config =
        match Sys.getenv_opt "LIBTMUX_STANDIN_CONFIG" with
        | Some file -> [ "-f"; file ]
        | None -> []
      in
      let arguments = (real :: config) @ arguments in
      let version = Sys.getenv_opt "LIBTMUX_STANDIN_VERSION"
      and hold = Sys.getenv_opt "LIBTMUX_STANDIN_HOLD"
      and slow =
        Option.map float_of_string (Sys.getenv_opt "LIBTMUX_STANDIN_SLOW")
      and cut = Sys.getenv_opt "LIBTMUX_STANDIN_CUT" <> None in
      if version <> None || hold <> None || slow <> None || cut then
        relay ~version ~hold ~slow ~cut real arguments;
      Unix.execv real (Array.of_list arguments)
  | None, None ->
      prerr_endline "tmux_standin: set LIBTMUX_STANDIN_REPLY or _TMUX";
      exit 2
