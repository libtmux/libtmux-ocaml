type signal = Number of int | Name of string
type exit = Exited of int | Signaled of signal

type state =
  | Running of { pid : int option }
  | Ended of { exit : exit; pid : int option; closed : bool }
