(** Native captured values, typed queries and explicit command descriptions.

    A {!Snapshot.t} owns immutable observations. Entity accessors and query
    evaluation perform no I/O, preserve captured order and remain usable after
    client closure. Use [Libtmux_unix.Client] or [Libtmux_eio.Client] to acquire
    or mutate state.

    Retaining any entity retains its complete snapshot graph. Copy scalar
    summaries when captured relationships are no longer needed. Targets omit the
    graph but remain restricted to their original {!Source.t}.

    {1 Typical flow}

    Capture explicitly, traverse {!Session.window_links} and {!Window.panes},
    filter with [Seq.filter] or {!Query.matching}, establish cardinality with
    {!Query.exactly_one}, then submit a command with a bound target.

    The core depends only on the standard library. Its abstract observations are
    safe to share; live clients and subscriptions belong to their backend.

    See the
    {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/graph.md}graph
     guide} for window links and the
    {{:https://github.com/libtmux/libtmux-ocaml/blob/master/docs/queries.md}query
     guide} for native predicates and typed expressions. *)

(** Socket descriptions and default server selection. Explicit constructors
    neither read the environment nor start a daemon; {!Endpoint.from_env}
    resolves selector variables without starting a daemon. {!Source.t} adds the
    observed daemon and connection generation. *)
module Endpoint : sig
  type t
  (** A tmux socket description. *)

  type kind = Named_socket of string | Socket_path of string

  val named_socket : string -> t
  (** [named_socket name] describes tmux's [-L name] endpoint without reading
      selector variables. Raises [Invalid_argument] if [name] is empty, ["."] or
      [".."], or contains NUL or [/]. *)

  val socket_path : string -> t
  (** [socket_path path] describes an absolute [-S path] endpoint without
      reading selector variables. It does not check existence or resolve
      symbolic links. Raises [Invalid_argument] if [path] is relative, empty or
      contains NUL. *)

  val from_env : ?getenv:(string -> string option) -> ?cwd:string -> unit -> t
  (** Resolve the server tmux reaches when no explicit socket is chosen. Inspect
      [LIBTMUX_SOCKET_PATH] ([-S], ignoring [LIBTMUX_SOCKET] when both are set),
      else [LIBTMUX_SOCKET] ([-L]), else the socket path before the first comma
      in [TMUX] ([-S]), else tmux's [default] socket ([-L default]).

      Empty and whitespace-only values count as unset; other values are used
      untrimmed. Relative socket paths resolve against [cwd], defaulting to
      [Sys.getcwd ()]. Performs no tmux I/O. Raises [Invalid_argument] if [cwd]
      is not an absolute NUL-free path or the selected value fails
      {!socket_path} or {!named_socket} validation. *)

  val kind : t -> kind

  val equal : t -> t -> bool
  (** Equality compares descriptions, not server instances or resolved paths. *)

  val pp : Format.formatter -> t -> unit
end

(** Expected input, capture, capability and transport failures. Cancellation
    belongs to the chosen backend and is not converted into an ordinary error.
*)
module Error : sig
  type t =
    | Invalid_input of string
    | Malformed_data of string
    | Capture_raced of string
    | Unsupported_version of string
    | Unsupported_binding of string
    | Unsupported_capture_hooks
    | Unsupported of string
    | Closed
    | Disconnected of string
    | Filesystem of { operation : string; message : string }
    | Wrong_domain
    | Busy
    | Capacity of { resource : string; limit : int }
    | Stale_target
    | No_such_entity of { kind : string; id : string }
    | Respawned of { pane : string }
        (** The pane a backend's [Program] runs in was respawned, so what runs
            or ran there last is another process. *)
    | Command_failed of { command : string; message : string }
    | Deadline_exceeded
    | Not_started
    | Outcome_unknown of string

  val pp : Format.formatter -> t -> unit
end

(** A random connection-generation identifier. Reconnecting creates a new
    generation even when the socket and server PID are unchanged. *)
module Generation : sig
  type t

  val of_string : string -> (t, Error.t) result
  (** Import a 256-bit connection nonce as 64 lowercase hexadecimal characters.
      Backends generate a fresh random nonce for each connection. *)

  val to_string : t -> string
  val equal : t -> t -> bool
end

(** Endpoint and observed daemon identity for one connection generation.
    Constructing metadata alone does not establish a live binding. *)
module Source : sig
  type t

  val create :
    endpoint:Endpoint.t ->
    generation:Generation.t ->
    server_pid:int ->
    (t, Error.t) result
  (** Pure metadata import for capture adapters. This neither establishes a
      connection nor verifies process identity. The backend must bind the
      generation to a live daemon before it admits operations. *)

  val endpoint : t -> Endpoint.t
  val generation : t -> Generation.t
  val server_pid : t -> int

  val equal : t -> t -> bool
  (** Compare endpoint, observed daemon PID and connection generation.
      Independent connections compare unequal even when they observe the same
      PID. Equality establishes neither a live binding nor fresh observations.
  *)
end

module Client_name : sig
  type t
  (** A name in one connection generation, with current-name semantics. It does
      not identify a stable client incarnation; tmux may reuse client names. *)

  val source : t -> Source.t
  val to_string : t -> string
end

module type ID = sig
  type t

  val of_string : string -> (t, Error.t) result
  (** Accept a canonical prefixed decimal tmux ID in the uint32 range. *)

  val to_string : t -> string
  val equal : t -> t -> bool
  val compare : t -> t -> int
  val pp : Format.formatter -> t -> unit
end

(** Sealed scalar descriptors carrying entity and value types. Descriptors read
    captured data and provide trusted identities for {!Expr} values. Use
    {!Relation} for graph edges. *)
module Field : sig
  type _ kind = Bool : bool kind | Int : int kind | Text : string kind
  type ('entity, 'value) t
  type 'entity packed = Pack : ('entity, 'value) t -> 'entity packed

  val name : ('entity, 'value) t -> string
  val kind : ('entity, 'value) t -> 'value kind

  val get : ('entity, 'value) t -> 'entity -> 'value
  (** Canonical descriptors are sealed. Accessing a field reads captured data.
  *)
end

(** Typed edges in a captured graph. Many, one and optional relations are
    distinct; an unacquired relationship is never represented as an empty one.
*)
module Relation : sig
  module Many : sig
    type ('parent, 'child) t

    val name : ('parent, 'child) t -> string
  end

  module One : sig
    type ('parent, 'child) t

    val name : ('parent, 'child) t -> string
  end

  module Optional : sig
    type ('parent, 'child) t

    val name : ('parent, 'child) t -> string
  end
end

(** A captured session and its ordered window-link contexts. A session can
    contain repeated links to the same global window.

    {1 What is on here}

    A session is an observation: every function here reads captured data and
    performs no I/O. Acting on a session goes through {!Operations}. The members
    fall into a few groups:

    {b Identifying a session.} {!Session.id} returns the tmux ID as a
    {!Session.Id.t}, {!Session.name} returns the name and {!Session.attached}
    returns the number of clients attached, all as captured. {!Session.Id}
    parses and prints IDs.

    {!Session.id}, {!Session.name}, {!Session.attached} and {!Session.Id}

    {b Reaching windows.} {!Session.window_links} returns every captured link in
    capture order, including repeated links to one window. {!Session.windows}
    returns the distinct windows in first-link order.

    {!Session.window_links} and {!Session.windows}

    {b Comparing observations.} {!Session.same_entity} compares IDs within one
    {!Source.t} generation. {!Session.same_observation} also requires the same
    snapshot, so use these rather than polymorphic equality.

    {!Session.same_entity} and {!Session.same_observation}

    {b Addressing a session in an action.} {!Session.val-target} returns a
    {!Session.Target.t}, which drops the snapshot graph but stays bound to its
    {!Source.t}; {!Session.Target.of_id} builds one from an ID. Pass it to an
    operation such as {!Operations.rename_session}, {!Operations.create_window}
    or {!Operations.kill_session}. {!Session.source} returns the source the
    observation came from.

    {!Session.val-target}, {!Session.Target} and {!Session.source}

    {b Filtering a snapshot.} {!Session.Fields} holds the descriptors that
    {!Expr} predicates compare, one for each captured scalar, and
    {!Session.Relations} holds the edges that {!Expr.Rel} follows. Evaluating a
    predicate with {!Query.matching} is local.

    {!Session.Fields} and {!Session.Relations} *)
module rec Session : sig
  type t

  module Fields : sig
    val id : (t, string) Field.t
    val name : (t, string) Field.t
    val attached : (t, int) Field.t
  end

  module Relations : sig
    val window_links : (t, Window_link.t) Relation.Many.t
    val windows : (t, Window.t) Relation.Many.t
  end

  module Id : ID

  module Target : sig
    type t

    val of_id : source:Source.t -> Id.t -> t
    (** Describe a target in an existing connection generation. No I/O. *)

    val source : t -> Source.t
    val id : t -> Id.t
  end

  type target = Target.t

  val id : t -> Id.t
  val name : t -> string
  val attached : t -> int
  val source : t -> Source.t
  val target : t -> target

  val same_entity : t -> t -> bool
  (** Compare IDs within the same bound {!Source.t} generation. *)

  val same_observation : t -> t -> bool
  (** Compare entity identity and snapshot identity. *)

  val window_links : t -> Window_link.t Iarray.t
  (** All captured links, in capture order, including repeated windows. *)

  val windows : t -> Window.t Iarray.t
  (** Distinct windows in first-link order. All accesses are local. *)
end

(** A global window shared by its session links. Window index and current state
    belong to a link, while panes and geometry belong to the window.

    {1 What is on here}

    A window is an observation: every function here reads captured data and
    performs no I/O. Acting on a window goes through {!Operations}. The members
    fall into a few groups:

    {b Identifying a window.} {!Window.id} returns the tmux ID as a
    {!Window.Id.t} and {!Window.name} returns the name as captured. {!Window.Id}
    parses and prints IDs. The index and current state belong to a
    {!Window_link.t}, not to the window.

    {!Window.id}, {!Window.name} and {!Window.Id}

    {b Reading size and layout.} {!Window.width} and {!Window.height} return the
    size in cells. {!Window.layout} returns the layout string tmux reported;
    apply a new one with {!Operations.select_layout}.

    {!Window.width}, {!Window.height} and {!Window.layout}

    {b Reaching panes and links.} {!Window.panes} returns the window's captured
    panes. {!Window.links} returns each link that places the window in a
    session; one window can be linked into several sessions.

    {!Window.panes} and {!Window.links}

    {b Comparing observations.} {!Window.same_entity} compares IDs within one
    {!Source.t} generation. {!Window.same_observation} also requires the same
    snapshot, so use these rather than polymorphic equality.

    {!Window.same_entity} and {!Window.same_observation}

    {b Addressing a window in an action.} {!Window.val-target} returns a
    {!Window.Target.t}, which drops the snapshot graph but stays bound to its
    {!Source.t}; {!Window.Target.of_id} builds one from an ID. Pass it to an
    operation such as {!Operations.rename_window}, {!Operations.resize_window}
    or {!Operations.kill_window}. {!Window.source} returns the source the
    observation came from.

    {!Window.val-target}, {!Window.Target} and {!Window.source}

    {b Filtering a snapshot.} {!Window.Fields} holds the descriptors that
    {!Expr} predicates compare, one for each captured scalar, and
    {!Window.Relations} holds the edges that {!Expr.Rel} follows. Evaluating a
    predicate with {!Query.matching} is local.

    {!Window.Fields} and {!Window.Relations} *)
and Window : sig
  type t

  module Fields : sig
    val id : (t, string) Field.t
    val name : (t, string) Field.t
    val width : (t, int) Field.t
    val height : (t, int) Field.t
    val layout : (t, string) Field.t
  end

  module Relations : sig
    val panes : (t, Pane.t) Relation.Many.t
    val links : (t, Window_link.t) Relation.Many.t
  end

  module Id : ID

  module Target : sig
    type t

    val of_id : source:Source.t -> Id.t -> t
    val source : t -> Source.t
    val id : t -> Id.t
  end

  type target = Target.t

  val id : t -> Id.t
  val name : t -> string
  val width : t -> int
  val height : t -> int
  val layout : t -> string
  val source : t -> Source.t
  val target : t -> target

  val same_entity : t -> t -> bool
  (** Compare IDs within the same bound {!Source.t} generation. *)

  val same_observation : t -> t -> bool
  (** Compare entity identity and snapshot identity. *)

  val panes : t -> Pane.t Iarray.t
  val links : t -> Window_link.t Iarray.t
end

(** One captured session/index/window context. It is not a stable link
    incarnation across unlinking, movement or reindexing. *)
and Window_link : sig
  type t

  module Fields : sig
    val index : (t, int) Field.t
    val is_current : (t, bool) Field.t
  end

  module Relations : sig
    val session : (t, Session.t) Relation.One.t
    val window : (t, Window.t) Relation.One.t
  end

  val index : t -> int
  val is_current : t -> bool
  val session : t -> Session.t
  val window : t -> Window.t

  val same_context : t -> t -> bool
  (** Compare source, session, index and window. An equal context does not
      certify a stable link incarnation across reindexing or unlink/relink. *)

  val same_observation : t -> t -> bool
end

(** A captured pane with local geometry, process metadata and a window
    relationship. Use {!Pane.val-target} for explicit actions; reading the
    observation never refreshes it.

    {1 What is on here}

    A pane is an observation: every function here reads captured data and
    performs no I/O. Acting on a pane goes through {!Operations}. The members
    fall into a few groups:

    {b Identifying a pane.} {!Pane.id} returns the tmux ID as a {!Pane.Id.t},
    {!Pane.index} returns the position in its window and {!Pane.title} returns
    the title, all as captured. {!Pane.Id} parses and prints IDs.

    {!Pane.id}, {!Pane.index}, {!Pane.title} and {!Pane.Id}

    {b Reading the process.} {!Pane.current_command} and {!Pane.current_path}
    return the command name and working directory tmux reported. {!Pane.pid}
    returns the process ID, absent when tmux reports no process. {!Pane.active}
    tells whether the pane was its window's active pane and {!Pane.dead} whether
    tmux reported it dead.

    {!Pane.current_command}, {!Pane.current_path}, {!Pane.pid}, {!Pane.active}
    and {!Pane.dead}

    {b Reading geometry.} {!Pane.width} and {!Pane.height} return the size in
    cells. {!Pane.left} and {!Pane.top} return the position in the window.

    {!Pane.width}, {!Pane.height}, {!Pane.left} and {!Pane.top}

    {b Reaching the window.} {!Pane.window} returns the window that holds the
    pane in the same snapshot. {!Window.panes} goes the other way.

    {!Pane.window}

    {b Comparing observations.} {!Pane.same_entity} compares IDs within one
    {!Source.t} generation. {!Pane.same_observation} also requires the same
    snapshot, so use these rather than polymorphic equality.

    {!Pane.same_entity} and {!Pane.same_observation}

    {b Addressing a pane in an action.} {!Pane.val-target} returns a
    {!Pane.Target.t}, which drops the snapshot graph but stays bound to its
    {!Source.t}; {!Pane.Target.of_id} builds one from an ID. Pass it to an
    operation such as {!Operations.send_text}, {!Operations.send_keys},
    {!Operations.split_pane} or {!Operations.kill_pane}. {!Pane.source} returns
    the source the observation came from.

    {!Pane.val-target}, {!Pane.Target} and {!Pane.source}

    {b Filtering a snapshot.} {!Pane.Fields} holds the descriptors that {!Expr}
    predicates compare, one for each captured scalar, and {!Pane.Relations}
    holds the edge that {!Expr.Rel} follows to the window. Evaluating a
    predicate with {!Query.matching} is local.

    {!Pane.Fields} and {!Pane.Relations} *)
and Pane : sig
  type t

  module Fields : sig
    val id : (t, string) Field.t
    val index : (t, int) Field.t
    val active : (t, bool) Field.t
    val dead : (t, bool) Field.t
    val title : (t, string) Field.t
    val current_command : (t, string) Field.t
    val current_path : (t, string) Field.t
    val width : (t, int) Field.t
    val height : (t, int) Field.t
    val left : (t, int) Field.t
    val top : (t, int) Field.t
  end

  module Relations : sig
    val window : (t, Window.t) Relation.One.t
  end

  module Id : ID

  module Target : sig
    type t

    val of_id : source:Source.t -> Id.t -> t
    val source : t -> Source.t
    val id : t -> Id.t
  end

  type target = Target.t

  val id : t -> Id.t
  val index : t -> int
  val active : t -> bool
  val dead : t -> bool
  val title : t -> string
  val current_command : t -> string
  val current_path : t -> string

  val pid : t -> int option
  (** The captured process ID, absent when tmux reports no process. *)

  val width : t -> int
  val height : t -> int
  val left : t -> int
  val top : t -> int
  val window : t -> Window.t
  val source : t -> Source.t
  val target : t -> target

  val same_entity : t -> t -> bool
  (** Compare IDs within the same bound {!Source.t} generation. *)

  val same_observation : t -> t -> bool
  (** Compare entity identity and snapshot identity. *)
end

and Client_observation : sig
  type t

  module Fields : sig
    val name : (t, string) Field.t
    val pid : (t, int) Field.t
    val width : (t, int) Field.t
    val control_mode : (t, bool) Field.t
  end

  module Relations : sig
    val session : (t, Session.t) Relation.Optional.t
  end

  val name : t -> string
  val pid : t -> int
  val width : t -> int

  val height : t -> int option
  (** No height is reported until the client has a started terminal. *)

  val control_mode : t -> bool
  val source : t -> Source.t

  val current_name : t -> Client_name.t
  (** Address whichever client has this name when a command executes. *)

  val session : t -> Session.t option
  (** [None] means the captured client has no attached session. *)

  val same_observation : t -> t -> bool
  (** Client names may be reused. No cross-snapshot entity equality is offered.
  *)
end

(** A complete immutable graph captured over an acquisition interval.
    Collections are replayable immutable arrays. Capturing several tmux commands
    does not establish an atomic transaction. *)
module Snapshot : sig
  type t

  module Id : sig
    type t

    val of_string : string -> (t, Error.t) result
    val to_string : t -> string
    val equal : t -> t -> bool
  end

  module Input : sig
    type session = { id : Session.Id.t; name : string; attached : int }

    type window = {
      id : Window.Id.t;
      name : string;
      width : int;
      height : int;
      layout : string;
    }

    type window_link = {
      session_id : Session.Id.t;
      window_id : Window.Id.t;
      index : int;
      is_current : bool;
    }

    type pane = {
      id : Pane.Id.t;
      window_id : Window.Id.t;
      index : int;
      active : bool;
      dead : bool;
      title : string;
      current_command : string;
      current_path : string;
      pid : int option;
      width : int;
      height : int;
      left : int;
      top : int;
    }

    type client = {
      name : string;
      session_id : Session.Id.t option;
      pid : int;
      width : int;
      height : int option;
      control_mode : bool;
    }
  end

  val create :
    source:Source.t ->
    id:Id.t ->
    started_at_ns:int64 ->
    finished_at_ns:int64 ->
    sessions:Input.session list ->
    windows:Input.window list ->
    window_links:Input.window_link list ->
    panes:Input.pane list ->
    clients:Input.client list ->
    (t, Error.t) result
  (** Validate and materialize a complete captured graph without I/O. Equal
      duplicate global rows collapse in first-occurrence order; conflicting rows
      and dangling references return {!Error.Capture_raced}. Links at different
      indexes remain distinct, including within one session. At most 10,000
      input rows are admitted. Each session needs one current link and each
      window one active pane. Capture spans an interval, not an atomic instant.
      Input strings are bytes; no Unicode normalization is performed. *)

  val id : t -> Id.t
  val source : t -> Source.t
  val started_at_ns : t -> int64
  val finished_at_ns : t -> int64
  val sessions : t -> Session.t Iarray.t
  val windows : t -> Window.t Iarray.t
  val window_links : t -> Window_link.t Iarray.t
  val panes : t -> Pane.t Iarray.t

  val clients : t -> Client_observation.t Iarray.t
  (** Collections and their contents are immutable. They retain capture order,
      are replayable and remain readable after the acquiring client closes. *)

  val find_session : t -> Session.Id.t -> Session.t option
  val find_window : t -> Window.Id.t -> Window.t option
  val find_pane : t -> Pane.Id.t -> Pane.t option
end

module Formats : sig
  module Kind : sig
    type t = Text | Timestamp
  end

  module Context : sig
    type t =
      | Server
      | Connection
      | Session
      | Window
      | Window_link
      | Pane
      | Client
      | Buffer
      | Mouse
      | Command
  end

  type descriptor = {
    name : string;
    kind : Kind.t;
    contexts : Context.t list;
    versions : string list;
  }
  (** Metadata generated from pinned tmux format callbacks. [contexts] lists
      direct context dependencies, not a promise that a value exists. Caller
      variables from hooks and menus are outside this built-in catalog. *)

  type observation =
    | Snapshot of Snapshot.t
    | Session of Session.t
    | Window of Window.t
    | Window_link of Window_link.t
    | Pane of Pane.t
    | Client of Client_observation.t

  type scalar = Bool of bool | Int of int | Text of string

  type state =
    | Value of scalar
    | Missing
    | Unacquired
    | Unsupported
        (** [Missing] is an absence explicitly recorded in the observation, such
            as a client without terminal height. [Unacquired] means no captured
            value for this observation, including ambiguous session context for
            a pane. [Unsupported] means the name is outside the selected
            release's catalog. [Value (Text "")] is a captured empty string,
            never inferred absence. *)

  val catalog : version:string -> (descriptor Iarray.t, Error.t) result
  val describe : version:string -> string -> (descriptor option, Error.t) result

  val lookup :
    version:string -> observation -> string -> (state, Error.t) result
  (** No I/O. Supply the version recorded by the acquiring client's [version]
      accessor. Unsupported catalog versions return an error. Native typed
      accessors remain the primary API; lookup does not acquire extra fields. *)
end

(** Built-in model witnesses and canonical field lookup for typed codecs.
    Untrusted field names must resolve against the selected model. *)
module Model : sig
  type 'a t

  val session : Session.t t
  val window : Window.t t
  val window_link : Window_link.t t
  val pane : Pane.t t
  val client : Client_observation.t t
  val name : 'a t -> string
  val fields : 'a t -> 'a Field.packed list
  val find_field : 'a t -> string -> 'a Field.packed option
end

(** Inspectable predicates whose entity and operand types are checked by the
    compiler. Combine native closures separately with [Seq.filter]. Evaluation
    follows captured relationships without acquisition or hidden caches. *)
module Expr : sig
  type 'entity t

  val all : 'a t list -> 'a t
  (** Boolean conjunction; the empty conjunction is true. *)

  val any : 'a t list -> 'a t
  (** Boolean disjunction; the empty disjunction is false. *)

  val not_ : 'a t -> 'a t

  module Bool : sig
    val equal : ('a, bool) Field.t -> bool -> 'a t
    val is_true : ('a, bool) Field.t -> 'a t
    val is_false : ('a, bool) Field.t -> 'a t
  end

  module Int : sig
    val equal : ('a, int) Field.t -> int -> 'a t
    val lt : ('a, int) Field.t -> int -> 'a t
    val le : ('a, int) Field.t -> int -> 'a t
    val gt : ('a, int) Field.t -> int -> 'a t
    val ge : ('a, int) Field.t -> int -> 'a t
    val is_in : ('a, int) Field.t -> int list -> 'a t
  end

  module Text : sig
    val equal : ('a, string) Field.t -> string -> 'a t
    val starts_with : ('a, string) Field.t -> string -> 'a t
    val ends_with : ('a, string) Field.t -> string -> 'a t
    val contains : ('a, string) Field.t -> string -> 'a t

    val is_in : ('a, string) Field.t -> string list -> 'a t
    (** Comparisons use exact bytes, without case folding or normalization. The
        empty substring matches every string. *)
  end

  module Rel : sig
    val any : ('a, 'b) Relation.Many.t -> 'b t -> 'a t
    val all : ('a, 'b) Relation.Many.t -> 'b t -> 'a t

    val none : ('a, 'b) Relation.Many.t -> 'b t -> 'a t
    (** On empty relations, [any] is false; [all] and [none] are true. One child
        must satisfy the complete nested expression. *)

    val is : ('a, 'b) Relation.One.t -> 'b t -> 'a t
    val exists : ('a, 'b) Relation.Optional.t -> 'b t -> 'a t
    val is_absent : ('a, 'b) Relation.Optional.t -> 'a t
  end

  val compile : 'a t -> 'a -> bool
  (** Prepare a reusable predicate. Compilation and evaluation perform no I/O.
  *)

  val pp : Format.formatter -> 'a t -> unit
  val describe : 'a t -> string

  type _ comparison =
    | Bool_equal : bool -> bool comparison
    | Int_equal : int -> int comparison
    | Int_lt : int -> int comparison
    | Int_le : int -> int comparison
    | Int_gt : int -> int comparison
    | Int_ge : int -> int comparison
    | Int_in : int list -> int comparison
    | Text_equal : string -> string comparison
    | Text_starts_with : string -> string comparison
    | Text_ends_with : string -> string comparison
    | Text_contains : string -> string comparison
    | Text_in : string list -> string comparison

  type 'a view =
    | Compare : ('a, 'v) Field.t * 'v comparison -> 'a view
    | All of 'a t list
    | Any of 'a t list
    | Not of 'a t
    | Related_any : ('a, 'b) Relation.Many.t * 'b t -> 'a view
    | Related_all : ('a, 'b) Relation.Many.t * 'b t -> 'a view
    | Related_none : ('a, 'b) Relation.Many.t * 'b t -> 'a view
    | Related_one : ('a, 'b) Relation.One.t * 'b t -> 'a view
    | Related_optional : ('a, 'b) Relation.Optional.t * 'b t -> 'a view
    | Absent : ('a, 'b) Relation.Optional.t -> 'a view

  val view : 'a t -> 'a view
  (** Typed read-only inspection for codecs and planners. A view cannot add
      custom accessors or closures to an expression. *)
end

(** Explicit source-filter planning for a new acquisition. A plan separates
    supported tmux predicates from residual local evaluation; it never changes
    the I/O-free contract of {!Query.matching}. Backend capture operations
    acquire a complete graph and do not consume these plans. *)
module Plan : sig
  type pushdown = Auto | Never | Require_exact
  type t

  val panes : ?pushdown:pushdown -> Pane.t Expr.t -> (t, Error.t) result
  (** Plan without I/O. Exact lowering covers pane active/dead flags and
      complete Boolean combinations. Unsupported children prevent lowering the
      whole expression, including under OR and NOT. Relationships always stay
      local. [Require_exact] rejects an unsupported expression before
      acquisition. *)

  val source_filter : t -> string option
  val residual : t -> Pane.t Expr.t
  val required_fields : t -> string list
  val required_relations : t -> string list
  val explanation : t -> string
  val pp : Format.formatter -> t -> unit
end

module Cardinality : sig
  type error = No_match | Multiple_matches of { at_least : int }

  val pp_error : Format.formatter -> error -> unit
end

(** Sequence adapters and bounded cardinality checks over captured values.
    Matching preserves order and duplicates. Expected absence and ambiguity
    remain ordinary result values. *)
module Query : sig
  val matching : 'a Expr.t -> 'a Seq.t -> 'a Seq.t
  (** [matching expression] compiles once when the adapter is constructed.
      Filtering preserves order and duplicates. Snapshot-derived sequences
      replay captured values; arbitrary input sequences retain their effects,
      exceptions and replay semantics. No tmux acquisition occurs. *)

  val exactly_one : 'a Seq.t -> ('a, Cardinality.error) result
  (** Return the unique value. Stop when a second value is found; proving
      uniqueness requires exhausting the remaining sequence. The input's effects
      and exceptions propagate. This does not execute a mutation. *)

  val one_or_none : 'a Seq.t -> ('a option, Cardinality.error) result
  (** As {!exactly_one}, with [Ok None] for an empty sequence. Order and
      duplicate entries count toward cardinality; values are not deduplicated.
  *)
end

module Captured_text : sig
  type t = {
    bytes : string;
    source : Source.t;
    pane : Pane.Id.t;
    started_at_ns : int64;
    finished_at_ns : int64;
  }
  (** Ordinary rendered rows captured over an interval. This value has no
      implied relationship to a subscription cursor. *)
end

module Key : sig
  type t =
    | Enter
    | Tab
    | Escape
    | Backspace
    | Up
    | Down
    | Left
    | Right
    | Control of char
end

(** A process description with explicit argv or shell semantics, working
    directory and environment. Describing a process performs no I/O. *)
module Spawn : sig
  type command =
    | Default
    | Exec of { program : string; args : string list }
    | Shell of string

  type t = {
    command : command;
    cwd : string option;
    environment : (string * string) list;
  }

  val make : ?cwd:string -> ?environment:(string * string) list -> command -> t
  (** Describe a program without I/O. [Exec] preserves argv; [Shell] explicitly
      requests the daemon's configured shell. [cwd] must be absolute. Validation
      occurs at admission. With no arguments, [Exec] starts the program through
      [/usr/bin/env], or [/bin/sh] when its name contains [=], because tmux
      treats a single argument as shell code. Where that [/bin/sh] is bash, it
      can write to the screen first, such as a locale warning. That shell can
      change [IFS], [OPTIND] and [PPID] in the program's environment and drop
      variables whose names are not shell identifiers. tmux looks a name without
      a slash up in the new pane's [PATH], which [environment] can set.
      [Default] follows tmux defaults on creation and reuses the previous
      command on respawn. *)

  val default : t
end

module Geometry : sig
  type direction = Left | Right | Above | Below
  type size = Cells of int | Percent of int
end

module Layout : sig
  type t =
    | Even_horizontal
    | Even_vertical
    | Main_horizontal
    | Main_vertical
    | Tiled
    | Custom of string
end

(** IDs reported by a successful creation reply. Only the requested kind is
    newly created; the other fields can describe existing containers. *)
module Created : sig
  type t = {
    session : Session.target;
    window : Window.target;
    pane : Pane.target;
    window_index : int;
    pane_index : int;
  }
  (** IDs returned by the creation command, without a second capture. Indexes
      describe the creation response and may change afterward. Only the resource
      requested by the command is newly created: splitting a pane does not
      create the reported session or window. *)
end

(** Whether the program in a pane still runs, or how it ended. tmux reports an
    exit only for a pane its [remain-on-exit] option kept; the backends'
    [Program] modules set that up before they start a program. Reading these
    values performs no I/O. *)
module Program : sig
  type signal =
    | Number of int
    | Name of string
        (** The signal that ended a program, as tmux spells it: a number on
            Linux and a name without the [SIG] prefix where the platform has a
            signal-name table. *)

  type exit =
    | Exited of int
    | Signaled of signal
        (** [Exited status] is the program's own exit, whose status can be
            nonzero. *)

  type state =
    | Running of { pid : int option }
    | Ended of { exit : exit; pid : int option; closed : bool }
        (** What tmux reports for a pane's program. [Running] means tmux has not
            collected it yet, and [pid] is then that process. [Ended] means tmux
            collected it, so [pid] names a process that is gone. While [closed]
            is false the pane's terminal is still open and its last output can
            still arrive; once it is true the screen no longer changes.

            [pid] is [None] where tmux does not name the process: on tmux 3.8, a
            pane whose terminal is closed, whether its program has ended or not.
            A pane that [respawn-pane -E] emptied after its program had ended
            reads as [Running] there. *)
end

module Environment : sig
  type scope = Global | Session of Session.target
  type value = Value of string | Removed
  type entry = { name : string; value : value }

  type t = {
    source : Source.t;
    scope : scope;
    hidden : bool;
    entries : entry Iarray.t;
    started_at_ns : int64;
    finished_at_ns : int64;
  }
  (** One captured environment table, in tmux order. [hidden] selects hidden
      variables exclusively. Session tables contain local entries, including
      removal markers; they do not merge the global environment. *)

  val lookup : t -> string -> value option
  (** No I/O. [None] means absent from the selected table and visibility.
      [Removed] masks a global value; [Value ""] is an explicitly empty value.
      Names must be ASCII identifiers; values preserve non-NUL bytes. *)
end

(** Version-aware option descriptors and captured scoped values. Sparse array
    indexes and inherited entries retain their tmux meaning. *)
module Options : sig
  module Kind : sig
    type t = Text | Number | Flag | Choice | Key | Colour | Commands
  end

  type descriptor = {
    name : string;
    kind : Kind.t;
    array : bool;
    hook : bool;
    scopes : [ `Server | `Session | `Window | `Pane ] list;
    versions : string list;
  }
  (** Generated upstream descriptors. [versions] lists qualified releases; user
      options have no built-in release history. *)

  type scope =
    | Server
    | Global_sessions
    | Global_windows
    | Session of Session.target
    | Window of Window.target
    | Pane of Pane.target

  type scalar =
    | Text of string
    | Integer of int64
    | Bool of bool
    | Choice of string
    | Key of string
    | Colour of string
    | Commands of string

  type value = Scalar of scalar | Array of (int * scalar) Iarray.t
  type entry = { descriptor : descriptor; value : value; inherited : bool }

  type t = {
    source : Source.t;
    scope : scope;
    include_inherited : bool;
    entries : entry Iarray.t;
    started_at_ns : int64;
    finished_at_ns : int64;
  }
  (** Captured options in tmux order, with original array indexes. An empty
      array differs from an absent local entry. No accessor performs I/O. *)

  val catalog : version:string -> (descriptor Iarray.t, Error.t) result
  val describe : version:string -> string -> (descriptor, Error.t) result

  val lookup : t -> string -> entry option
  (** [None] means absent from this capture's selected scope and inheritance
      policy. Use [describe] to distinguish an unsupported built-in name. *)
end

module Hook : sig
  type command = { name : string; arguments : string list }
  (** A tmux command and its distinct arguments. Setting a hook encodes these as
      command data; it does not concatenate arguments into shell code.
      Argument-specific tmux behavior, including format expansion, still applies
      when the hook runs. *)
end

(** Typed descriptions of explicit acquisition and mutation operations.
    Construction performs no I/O; a backend validates and admits the command. *)
module Command : sig
  type mutation =
    | Kill_session of Session.target
    | Kill_window of Window.target
    | Kill_pane of Pane.target
    | Kill_server
    | Select_window_at of Session.target * int
    | Unlink_window_at of {
        session : Session.target;
        index : int;
        allow_kill : bool;
      }
    | Link_window of {
        window : Window.target;
        session : Session.target;
        index : int;
      }
    | Move_window_at of {
        from_session : Session.target;
        from_index : int;
        session : Session.target;
        index : int;
      }
    | Select_pane of Pane.target
    | Set_pane_title of Pane.target * string
    | Resize_pane of {
        pane : Pane.target;
        width : int option;
        height : int option;
      }
    | Resize_window of {
        window : Window.target;
        width : int option;
        height : int option;
      }
    | Select_layout of Window.target * Layout.t
    | Cycle_layout of Window.target * [ `Next | `Previous ]
    | Move_pane of {
        pane : Pane.target;
        beside : Pane.target;
        direction : Geometry.direction;
        size : Geometry.size option;
      }
    | Swap_panes of Pane.target * Pane.target
    | Rotate_panes of Window.target * [ `Forward | `Backward ]
    | Zoom_pane of Pane.target
    | Respawn_pane of {
        pane : Pane.target;
        spawn : Spawn.t;
        kill_running : bool;
      }
    | Clear_history of Pane.target
    | Set_environment of {
        scope : Environment.scope;
        name : string;
        value : string;
        hidden : bool;
      }
    | Unset_environment of Environment.scope * string
    | Remove_environment of Environment.scope * string
    | Set_option of {
        scope : Options.scope;
        name : string;
        index : int option;
        value : Options.scalar;
        append : bool;
      }
    | Unset_option of Options.scope * string * int option
    | Clear_option_array of Options.scope * string
    | Set_hook of {
        scope : Options.scope;
        name : string;
        index : int option;
        commands : Hook.command list;
        append : bool;
      }
    | Remove_hook of Options.scope * string * int option
    | Run_hook of Options.scope * string
    | Switch_client_at of {
        client : Client_name.t;
        session : Session.target;
        update_environment : bool;
      }
    | Request_detach_client_at of Client_name.t
    | Refresh_client_at of Client_name.t * bool
    | Resize_control_client_at of {
        client : Client_name.t;
        width : int;
        height : int;
      }

  type 'a t
  (** An immutable description, validated by a backend before admission.
      Constructing or inspecting it performs no I/O. *)

  type _ view =
    | Capture : Snapshot.t view
    | Capture_text : {
        pane : Pane.t;
        start : int;
        end_ : int;
        scratch_dir : string;
      }
        -> Captured_text.t view
    | Rename_window : Window.target * string -> unit view
    | Rename_session : Session.target * string -> unit view
    | Send_text : Pane.target * string -> unit view
    | Send_keys : Pane.target * Key.t list -> unit view
    | Wait_for : string -> unit view
    | Signal : string -> unit view
    | Capture_environment : Environment.scope * bool -> Environment.t view
    | Capture_options : Options.scope * bool -> Options.t view
    | Read_option : Options.scope * string * bool -> Options.value option view
    | Capture_hooks : Options.scope -> Options.t view
    | Read_hook : Options.scope * string * bool -> Options.value option view
    | Program_state : Pane.target -> Program.state view
    | Mutate : mutation -> unit view
    | Create_session : {
        name : string;
        window_name : string option;
        width : int;
        height : int;
        spawn : Spawn.t;
      }
        -> Created.t view
    | Create_window : {
        session : Session.target;
        index : int option;
        name : string option;
        spawn : Spawn.t;
      }
        -> Created.t view
    | Split_pane : {
        pane : Pane.target;
        direction : Geometry.direction;
        size : Geometry.size option;
        spawn : Spawn.t;
      }
        -> Created.t view
    | Break_pane : {
        pane : Pane.target;
        session : Session.target;
        index : int;
        name : string option;
      }
        -> Created.t view

  val view : 'a t -> 'a view
  (** Read-only inspection for transport adapters. *)
end

(** Future observed pane bytes, local cursors and explicit continuity loss.
    Output cursors are unrelated to snapshot times or server-side history. *)
module Output : sig
  type cursor = { generation : Generation.t; offset : int64 }
  (** [offset] is the number of observed bytes through the end of a Data event.
      Cursors from different subscription generations are unrelated. No cursor
      identifies a snapshot instant or a server-side historical position. *)

  type reason =
    | Overflow
    | Membership_changed
    | Server_paused
    | Cancelled
    | Client_closed
    | Transport_error of Error.t

  type event =
    | Data of { cursor : cursor; bytes : string }
    | Gap of { after : cursor option; lost_bytes : int option; reason : reason }
    | End of reason
        (** Immutable event values. [Gap.after] is the last cursor delivered to
            the caller. Unknown loss is [None]. A gap ends continuity and is
            followed by End; recover with a fresh capture and a new
            subscription. Data preserves bytes, including NUL and invalid UTF-8.
            It is future observed output, not rendered text or historical
            reconstruction. *)

  val reason_pp : Format.formatter -> reason -> unit

  type wait_error =
    | Ended of reason
    | Failure of Error.t
        (** A future-byte wait either loses its subscription's continuity or
            fails an operation. Neither result establishes that the text was
            absent earlier. *)
end

(** Construct typed tmux operations for a backend client. Observations are
    immutable, mutations use explicit targets, and no command retries a mutation
    against another connection generation. Construction performs no I/O; the
    descriptions below state what execution does.

    {1 What is on here}

    Each function returns a {!Command.t} that a backend client runs. A function
    ending in [_at] addresses the window at an index, or the client bearing a
    name, as it is when the command runs rather than when a snapshot was
    captured. The functions fall into a few groups:

    {b Capturing state.} {!Operations.capture} acquires the complete session,
    window-link and pane graph as a {!Snapshot.t}. {!Operations.capture_text}
    returns the visible rows of one captured pane as a {!Captured_text.t}.
    Neither changes a session, window or pane.

    {!Operations.capture} and {!Operations.capture_text}

    {b Sending input and synchronizing.} {!Operations.send_text} writes literal
    bytes to a pane and {!Operations.send_keys} sends named keys in order;
    neither adds an Enter. {!Operations.wait_for} waits on a named tmux
    semaphore and {!Operations.signal} releases a waiter or keeps the signal for
    a later wait. {!Operations.signal} does not signal an OS process.

    {!Operations.send_text}, {!Operations.send_keys}, {!Operations.wait_for} and
    {!Operations.signal}

    {b Creating things.} {!Operations.create_session} creates a detached session
    and fails on a name collision. {!Operations.create_window} adds a detached
    window to a session and rejects an occupied explicit index.
    {!Operations.split_pane} adds a detached pane beside a target, and
    {!Operations.break_pane} moves an existing pane into a new window at an
    explicit index. Each returns a {!Created.t} with the IDs tmux reports.

    {!Operations.create_session}, {!Operations.create_window},
    {!Operations.split_pane} and {!Operations.break_pane}

    {b Changing sessions and clients.} {!Operations.kill_session} removes a
    session and its window links, destroying windows that have no other link,
    and may stop tmux when it removes the last session.
    {!Operations.switch_client_at} moves a terminal or a control client to a
    session without opening a terminal, and
    {!Operations.request_detach_client_at} confirms that tmux processed the
    request, not that the client exited.

    - Sessions: {!Operations.rename_session} and {!Operations.kill_session}
    - Clients: {!Operations.switch_client_at},
      {!Operations.request_detach_client_at}, {!Operations.refresh_client_at}
      and {!Operations.resize_control_client_at}

    {b Changing windows.} {!Operations.kill_window} destroys the window, all its
    session links and every pane in it, while {!Operations.unlink_window_at}
    removes one link and tmux rejects removing a window's last link unless
    [allow_kill] is true. {!Operations.link_window} adds a link at an unoccupied
    index and {!Operations.move_window_at} moves a link. Resize and layout
    functions request a geometry: tmux can constrain the result, so capture
    again to observe it.

    {!Operations.rename_window}, {!Operations.select_window_at},
    {!Operations.link_window}, {!Operations.unlink_window_at},
    {!Operations.move_window_at}, {!Operations.resize_window},
    {!Operations.select_layout}, {!Operations.cycle_layout} and
    {!Operations.kill_window}

    {b Changing panes.} {!Operations.select_pane} makes a pane active in its
    window and {!Operations.set_pane_title} sets its title as literal text.
    {!Operations.resize_pane}, {!Operations.move_pane},
    {!Operations.swap_panes}, {!Operations.rotate_panes} and
    {!Operations.zoom_pane} rearrange panes without changing which process runs
    in which pane. {!Operations.respawn_pane} starts a command in an existing
    pane, replacing a running process only with [kill_running:true], and
    {!Operations.kill_pane} destroys the pane and its process.

    {!Operations.select_pane}, {!Operations.set_pane_title},
    {!Operations.resize_pane}, {!Operations.move_pane},
    {!Operations.swap_panes}, {!Operations.rotate_panes},
    {!Operations.zoom_pane}, {!Operations.respawn_pane},
    {!Operations.clear_history} and {!Operations.kill_pane}

    {b Reading a program's exit.} {!Operations.program_state} reports whether
    the program in a pane still runs or how it ended. tmux keeps that result
    only for a pane its [remain-on-exit] option retained; the backends'
    [Program] modules start a program that way and own it to the end. It needs
    tmux 3.7 or newer, as they do.

    {!Operations.program_state}

    {b Options, hooks and environment.} Every option and hook function takes an
    {!Options.type-scope}, so one function serves the server, the global session
    and window tables, and a session, window or pane. Option text is literal,
    with tmux format expansion disabled, and {!Operations.set_hook} encodes
    {!Hook.command} values as command data, not shell code.
    {!Operations.unset_environment} removes the local entry so a global value
    applies again, while {!Operations.remove_environment} stores a removal
    marker that excludes the variable from future panes.

    - Options: {!Operations.capture_options}, {!Operations.read_option},
      {!Operations.set_option}, {!Operations.unset_option} and
      {!Operations.clear_option_array}
    - Hooks: {!Operations.capture_hooks}, {!Operations.read_hook},
      {!Operations.set_hook}, {!Operations.remove_hook} and
      {!Operations.run_hook}
    - Environment: {!Operations.capture_environment},
      {!Operations.set_environment}, {!Operations.unset_environment} and
      {!Operations.remove_environment} *)
module Operations : sig
  val capture : unit -> Snapshot.t Command.t
  (** Capture and validate the complete session/window-link/pane graph. The
      result records an acquisition interval, not an atomic server instant. *)

  val capture_text :
    ?scratch_dir:string ->
    Pane.t ->
    start:int ->
    end_:int ->
    Captured_text.t Command.t
  (** Capture inclusive visible rows through an operation-owned temporary file.
      Require [0 <= start <= end_ < Pane.height pane]; scrollback is excluded.
      Retained bytes survive client close. The scratch directory must share the
      daemon filesystem. *)

  val rename_window : Window.target -> name:string -> unit Command.t
  (** Set the global window name. Every session link observes the new name on
      its next capture; existing snapshots retain the old value. *)

  val rename_session : Session.target -> name:string -> unit Command.t
  (** Set the session name, rejecting a conflicting existing name. Bound IDs
      remain usable; existing snapshots retain their captured names. *)

  val switch_client_at :
    ?update_environment:bool ->
    Client_name.t ->
    session:Session.target ->
    unit Command.t
  (** Switch the client currently bearing this name to the bound session.
      Environment updates are disabled by default. This can move either a
      terminal client or a control client; it does not open a new terminal. *)

  val request_detach_client_at : Client_name.t -> unit Command.t
  (** Request detachment of the client currently bearing this name. Success
      confirms request processing, not peer exit. Detaching the library's own
      primary lane can lose the response and retire its generation. *)

  val refresh_client_at : ?status_only:bool -> Client_name.t -> unit Command.t
  (** Request a redraw; no terminal-rendering completion is implied. *)

  val resize_control_client_at :
    Client_name.t -> width:int -> height:int -> unit Command.t
  (** Set a control client's reported size. tmux rejects terminal clients. *)

  val send_text : Pane.target -> text:string -> unit Command.t
  (** Literal bytes, without an implicit Enter. NUL is rejected at admission. *)

  val send_keys : Pane.target -> Key.t list -> unit Command.t
  (** Send named tmux keys in order, without an implicit Enter. Use {!send_text}
      for literal bytes rather than key interpretation. *)

  val wait_for : string -> unit Command.t
  (** Wait on a named tmux semaphore using a dedicated bound lane. *)

  val signal : string -> unit Command.t
  (** Signal a named tmux semaphore, releasing a waiter or retaining the signal
      for a later {!wait_for}. This does not signal an OS process. *)

  val capture_environment :
    ?hidden:bool -> Environment.scope -> Environment.t Command.t
  (** Acquire a bounded table through a read-only command process. Its response
      must identify the bound daemon while the original pidfd remains live.
      Unsupported external variable names fail decoding; they are not omitted.
  *)

  val set_environment :
    ?hidden:bool -> Environment.scope -> name:string -> string -> unit Command.t
  (** Set a local environment value for future pane processes. [hidden] defaults
      to false; hidden values remain internal to tmux. Existing processes keep
      their environment. *)

  val unset_environment : Environment.scope -> string -> unit Command.t
  (** Remove the local entry, allowing a global value to apply to future panes.
  *)

  val remove_environment : Environment.scope -> string -> unit Command.t
  (** Store a removal marker, excluding the variable from future panes. *)

  val capture_options :
    ?include_inherited:bool -> Options.scope -> Options.t Command.t
  (** Acquire one bounded option table, excluding hooks. The default includes
      only local entries. Inherited table enumeration includes built-ins;
      inherited user options require [read_option] with their explicit name.
      Built-in descriptors cover every supported release from tmux 3.3a through
      3.8; other versions return {!Error.Unsupported}. *)

  val read_option :
    ?include_inherited:bool ->
    Options.scope ->
    string ->
    Options.value option Command.t
  (** Read one exact name, including user-option inheritance. [None] means no
      entry under the selected policy. An invalid target remains an error. The
      default follows inheritance; this does not identify the defining parent
      scope. *)

  val set_option :
    ?index:int ->
    ?append:bool ->
    Options.scope ->
    name:string ->
    Options.scalar ->
    unit Command.t
  (** Validate the scope and scalar kind before admission. Array values require
      an index, or [append:true]. Without an index, tmux splits appended text
      using the option's separator and fills the lowest unused indexes. Text is
      literal; tmux format expansion is disabled. Hooks use a separate
      operation. *)

  val unset_option : ?index:int -> Options.scope -> string -> unit Command.t
  (** Remove a local override or one array element. Global built-ins reset to
      their tmux defaults; this does not recursively unset child overrides. *)

  val clear_option_array : Options.scope -> string -> unit Command.t
  (** Set a local empty array, masking inheritance. *)

  val capture_hooks : Options.scope -> Options.t Command.t
  (** Capture locally configured built-in hooks. Command values are tmux's
      printed representation, retained as data. *)

  val read_hook :
    ?include_inherited:bool ->
    Options.scope ->
    string ->
    Options.value option Command.t
  (** Read an exact hook name. Inheritance is included by default; [None] means
      no entry under the selected policy. Missing targets remain errors. *)

  val set_hook :
    ?index:int ->
    ?append:bool ->
    Options.scope ->
    name:string ->
    Hook.command list ->
    unit Command.t
  (** Set a hook to a nonempty command list. Without an index, replace the whole
      hook array, or fill the lowest free index when appending. An explicit
      [@name] custom hook stores command text as a user option; it requires
      complete replacement and has no array indexes. [read_hook] returns its
      [Options.Text] value; bulk hook capture includes built-ins. Commands may
      cause arbitrary tmux effects when triggered. Hooks that print output are
      outside the supported control transport contract. *)

  val remove_hook : ?index:int -> Options.scope -> string -> unit Command.t
  (** Remove the local hook or one indexed array entry. An inherited hook may
      become effective again; this does not stop work it already started. *)

  val run_hook : Options.scope -> string -> unit Command.t
  (** Run the effective hook in an explicit session, window or pane context. A
      successful result follows completion of its synchronous command queue.
      Background work started by a hook has its own lifetime. A later hook
      failure returns an uncertain outcome; preceding effects remain. Named [@]
      hooks return [Unsupported] because tmux can hide their parse failures in
      the server log. Configuration and inspection remain available. *)

  val create_session :
    ?window_name:string ->
    ?width:int ->
    ?height:int ->
    ?spawn:Spawn.t ->
    name:string ->
    unit ->
    Created.t Command.t
  (** Create a detached session on the bound daemon. Name collisions fail. *)

  val create_window :
    ?index:int ->
    ?name:string ->
    ?spawn:Spawn.t ->
    Session.target ->
    Created.t Command.t
  (** Create detached, rejecting an occupied explicit index. *)

  val split_pane :
    ?size:Geometry.size ->
    ?spawn:Spawn.t ->
    Pane.target ->
    direction:Geometry.direction ->
    Created.t Command.t
  (** Create a detached pane beside the target and return the IDs reported by
      tmux. Omitted [size] lets tmux choose the split; tmux rejects splits when
      no space remains. *)

  val break_pane :
    ?name:string ->
    Pane.target ->
    session:Session.target ->
    index:int ->
    Created.t Command.t
  (** Move the pane into a new window at an explicit session index. An occupied
      destination fails. The returned IDs describe the resulting context; the
      pane itself already existed. *)

  val kill_session : Session.target -> unit Command.t
  (** Remove the session and its window links. Windows with no other links and
      their panes are destroyed. Removing the last session may stop tmux. *)

  val kill_window : Window.target -> unit Command.t
  (** Destroy the window, all its session links and every contained pane. This
      acts on the global window, not a single contextual link. *)

  val kill_pane : Pane.target -> unit Command.t
  (** Destroy the target pane and its running process. tmux removes a window
      that becomes empty and may remove its now-empty sessions. *)

  val kill_server : unit Command.t
  (** Stop the whole tmux server: destroy every session and window and close
      every client. The command has no reply. A backend reports success when the
      daemon it is bound to has exited, then retires its own connection; other
      clients of that daemon see it disconnect. *)

  val select_window_at : Session.target -> index:int -> unit Command.t
  (** Operate on the session's current index at execution, not an old link
      incarnation. *)

  val unlink_window_at :
    ?allow_kill:bool -> Session.target -> index:int -> unit Command.t
  (** Without [allow_kill], tmux rejects removal of the last link to a window.
  *)

  val link_window :
    Window.target -> session:Session.target -> index:int -> unit Command.t
  (** Add a session-specific link to the global window at [index], rejecting an
      occupied index. The source window and its panes stay shared. *)

  val move_window_at :
    Session.target ->
    from_index:int ->
    session:Session.target ->
    index:int ->
    unit Command.t
  (** Move the source session's current link at [from_index]. Destination
      collisions fail. *)

  val select_pane : Pane.target -> unit Command.t
  (** Make the pane active in its containing window. This does not open or
      attach a terminal client. *)

  val set_pane_title : Pane.target -> title:string -> unit Command.t
  (** Set the pane title as literal text, without tmux format expansion. A
      running terminal application can subsequently replace the title. *)

  val resize_pane : ?width:int -> ?height:int -> Pane.target -> unit Command.t
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. tmux can constrain the result to the
      available layout. Capture again to observe the actual dimensions. *)

  val resize_window :
    ?width:int -> ?height:int -> Window.target -> unit Command.t
  (** Request positive cell dimensions, supplying at least one dimension. Omit
      either dimension to retain it. Client-size and window-size policies can
      affect subsequent sizing. *)

  val select_layout : Window.target -> Layout.t -> unit Command.t
  (** Apply a preset or validated custom layout to the window. Pane geometry
      follows tmux layout rules; capture again to observe the result. *)

  val cycle_layout : Window.target -> [ `Next | `Previous ] -> unit Command.t
  (** Select the next or previous tmux preset layout for this window. *)

  val move_pane :
    ?size:Geometry.size ->
    Pane.target ->
    beside:Pane.target ->
    direction:Geometry.direction ->
    unit Command.t
  (** Move the source pane beside another pane, optionally setting the split
      size. Both targets must belong to the same bound generation. An emptied
      source window is removed by tmux. *)

  val swap_panes : Pane.target -> Pane.target -> unit Command.t
  (** Exchange pane positions without exchanging their identities or running
      processes. Both targets must belong to the same bound generation. *)

  val rotate_panes : Window.target -> [ `Forward | `Backward ] -> unit Command.t
  (** Rotate pane positions in the selected direction. Pane identities and
      running processes remain attached to their panes. *)

  val zoom_pane : Pane.target -> unit Command.t
  (** Toggle the window's zoom state around this pane. *)

  val respawn_pane :
    ?kill_running:bool -> Pane.target -> Spawn.t -> unit Command.t
  (** Start the supplied command in the existing pane. A running process causes
      failure unless [kill_running:true] explicitly replaces it. The pane ID
      remains unchanged. *)

  val clear_history : Pane.target -> unit Command.t
  (** Clear stored scrollback for this pane. The visible screen and running
      process remain; later captures cannot recover discarded history. *)

  val program_state : Pane.target -> Program.state Command.t
  (** Read whether the pane's program still runs or how it ended. tmux removes a
      pane whose program ends unless its [remain-on-exit] option keeps it, so an
      exit is reported only for a retained pane; a removed pane fails with
      {!Error.No_such_entity}. Needs tmux 3.7 or newer, as the backends'
      [Program] modules do: the result on an older daemon is
      {!Error.Unsupported_version}. *)
end
