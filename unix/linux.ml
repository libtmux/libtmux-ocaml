external pidfd_open : int -> Unix.file_descr = "libtmux_pidfd_open"
external pidfd_alive : Unix.file_descr -> bool = "libtmux_pidfd_alive"

external pidfd_send_signal : Unix.file_descr -> kill:bool -> unit
  = "libtmux_pidfd_send_signal"

external write : Unix.file_descr -> string -> int -> int -> int
  = "libtmux_write"

external inotify_watch : string -> Unix.file_descr = "libtmux_inotify_watch"
external monotonic_ns : unit -> int64 = "libtmux_monotonic_ns"
external random_bytes : unit -> string = "libtmux_random_bytes"

external poll :
  read:Unix.file_descr list ->
  write:Unix.file_descr list ->
  timeout:float ->
  bool = "libtmux_poll"

let nonce () =
  let bytes = random_bytes () in
  let digits = "0123456789abcdef" in
  String.init 64 (fun index ->
      let byte = Char.code bytes.[index / 2] in
      digits.[if index mod 2 = 0 then byte lsr 4 else byte land 15])

let now () = Int64.to_float (monotonic_ns ()) /. 1e9
