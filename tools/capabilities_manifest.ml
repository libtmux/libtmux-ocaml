(* Print the capability manifest the documentation site reads. The registry the
   backends' refusals read is the only source; [dune runtest] compares the
   output with the root capabilities.json and [dune promote] accepts it. *)
module C = Libtmux__Capabilities

type json =
  | String of string
  | Array of json list
  | Object of (string * json) list

let quoted text =
  let buffer = Buffer.create (String.length text + 2) in
  Buffer.add_char buffer '"';
  String.iter
    (function
      | '"' -> Buffer.add_string buffer "\\\""
      | '\\' -> Buffer.add_string buffer "\\\\"
      | c when Char.code c < 32 ->
          Buffer.add_string buffer (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char buffer c)
    text;
  Buffer.add_char buffer '"';
  Buffer.contents buffer

let rec render indent = function
  | String text -> quoted text
  | Array [] -> "[]"
  | Array items -> block indent "[" "]" (List.map (render (indent + 2)) items)
  | Object [] -> "{}"
  | Object members ->
      block indent "{" "}"
        (List.map
           (fun (name, value) -> quoted name ^ ": " ^ render (indent + 2) value)
           members)

and block indent opening closing lines =
  let inner = String.make (indent + 2) ' ' in
  opening ^ "\n"
  ^ String.concat ",\n" (List.map (fun line -> inner ^ line) lines)
  ^ "\n" ^ String.make indent ' ' ^ closing

let strings values = Array (List.map (fun value -> String value) values)

let command (value : C.command) =
  Object
    (("command", String value.command)
    :: (if value.flags = [] then [] else [ ("flags", strings value.flags) ]))

let capability (value : C.t) =
  Object
    [
      ("id", String value.id);
      ("name", String value.name);
      ("summary", String value.summary);
      ("since", String value.since);
      ("handling", String (match value.handling with C.Refuse -> "refuse"));
      ("error", String value.error);
      ("apis", strings value.apis);
      ("commands", Array (List.map command value.commands));
    ]

let () =
  print_endline
    (render 0
       (Object
          [
            ("schema", String "libtmux-capabilities/1");
            ("port", String "ocaml");
            ("floor", Object [ ("minimum", String C.floor) ]);
            ("capabilities", Array (List.map capability C.all));
            ("workarounds", Array []);
          ]))
