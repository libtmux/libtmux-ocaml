type handling = Refuse
type command = { command : string; flags : string list }

type t = {
  id : string;
  name : string;
  summary : string;
  since : string;
  handling : handling;
  error : string;
  apis : string list;
  commands : command list;
}

(* The release list is the one the connection's version check admits, so the
   floor moves with it. *)
let floor =
  match Option_catalog.versions with release :: _ -> release | [] -> ""

(* A release of that list. Older ones often lose the end of a large output, and
   those before 3.6 can report a finished program as still running;
   docs/compatibility.md gives the measurement. *)
let program_since = "3.7"

(* The error a backend returns when [supported] is false. *)
let refusal = "Libtmux.Error.t.Unsupported_version"

let program names =
  List.concat_map
    (fun backend -> List.map (fun name -> backend ^ ".Program." ^ name) names)
    [ "Libtmux_unix"; "Libtmux_eio" ]

let program_argv =
  {
    id = "program-argv";
    name = "Literal program arguments";
    summary =
      "Start a program in a pane from an executable and literal arguments that \
       no shell reads. Covers Program.start and Program.with_; Spawn.Exec \
       already carries literal arguments on existing Client creation calls \
       from tmux 3.3a.";
    since = program_since;
    handling = Refuse;
    error = refusal;
    apis = program [ "start"; "with_" ];
    commands = [ { command = "respawn-pane"; flags = [ "-k" ] } ];
  }

let program_owned =
  {
    id = "program-owned";
    name = "Owned terminal programs";
    summary =
      "Start a program in a pane the call creates, wait for its exit status or \
       signal, read its final screen, stop it and remove the pane.";
    since = program_since;
    handling = Refuse;
    error = refusal;
    apis =
      program [ "start"; "wait"; "screen"; "stop"; "with_" ]
      @ [
          "Libtmux.Operations.program_state";
          "Libtmux_unix.Client.program_state";
          "Libtmux_eio.Client.program_state";
        ];
    commands =
      [
        { command = "new-window"; flags = [ "-d"; "-P"; "-F" ] };
        { command = "set-option"; flags = [ "-p" ] };
        { command = "respawn-pane"; flags = [ "-k" ] };
        { command = "display-message"; flags = [ "-p"; "-F" ] };
        (* The daemon removes the pane, from a client of its own. *)
        { command = "run-shell"; flags = [ "-b" ] };
        { command = "if-shell"; flags = [ "-F" ] };
        { command = "kill-pane"; flags = [] };
        (* [screen] captures the graph, then the pane's rows through a
           buffer. *)
        { command = "list-sessions"; flags = [ "-F" ] };
        { command = "list-windows"; flags = [ "-a"; "-F" ] };
        { command = "list-panes"; flags = [ "-a"; "-F" ] };
        { command = "list-clients"; flags = [ "-F" ] };
        { command = "show-hooks"; flags = [ "-g"; "-w"; "-p" ] };
        { command = "capture-pane"; flags = [ "-b"; "-S"; "-E" ] };
        { command = "list-buffers"; flags = [ "-f"; "-F" ] };
        { command = "save-buffer"; flags = [ "-b" ] };
        { command = "delete-buffer"; flags = [ "-b" ] };
      ];
  }

let all = [ program_argv; program_owned ]

let supported capability ~version =
  let rec from = function
    | [] -> false
    | release :: later ->
        if release = capability.since then List.mem version (release :: later)
        else from later
  in
  from Option_catalog.versions
