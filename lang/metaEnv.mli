open Mlsem_types
open Mlsem_common

type builder = (Rstt.Var.t, Rstt.RowVar.t, Rstt.Builder.TId.t) Rstt.Builder.t
type funsig = (Rstt.Var.t, Rstt.RowVar.t, Rstt.Builder.TId.t) Rstt.FunSig.t

(* Declared signature of a function. It is kept in its [FunSig] form, as a
   signature containing label variables can only be converted to a
   set-theoretic type once these variables have been resolved (which requires
   the type of the argument the function is applied to). *)
type fsig
val mk_fsig : (builder -> GTy.t) -> funsig -> fsig
(* [mk_fsig build decl] is the signature [decl], the types it mentions being
   converted with [build] (which resolves the type aliases they use). *)
val arrows : fsig -> fsig list
(* The arrows of a signature (which is their intersection), each as a
   signature of its own, with the same restrictions. *)
val is_resolved : fsig -> bool
(* Whether the signature contains no label variable, i.e. whether it can be
   converted to a set-theoretic type as is. *)
val fsig_ty : ?polymorphic:bool -> fsig -> GTy.t
(* The type of the signature. If [polymorphic] is true (it defaults to false),
   its argument is built with a polymorphic identifier, so that it can be
   matched with the argument of any definition.
   @raise Invalid_argument if [is_resolved] is false. *)

type name = string option * string
(* A name, with its namespace ([None] for a global name). The names of the
   package being typed (cf. [set_self]) are the global ones. *)
val string_of_name : name -> string

type origin = Base | Default | Overload of string
(* Where a signature of a function comes from: the function itself, its default
   method, or its class-overload for a class (cf. [sigs]). *)

type sigs
(* Signatures declared for a variable. Those of a method [m], i.e. a generic
   declared as such (cf. [new_method]), are of four kinds:
   - its base signatures, i.e. the ones declared for [m] itself. Their first
     parameter is restricted to the values whose class has no class-overload
     of [m], i.e. to [<~@m, ...>] (with [@m] the method class of [m]), to the
     values that have no class (e.g. [NULL]), and may be absent;
   - the signatures of its default method [m.default] (cf.
     [generic_of_default]), restricted as the base ones. Contrarily to them, they
     are not always considered when the arguments of an application must be
     inferred (cf. [inference_guard]);
   - the signatures of its class-overloads, each with the class [c_i] it is the
     class-overload for. Their first parameter is restricted to
     [<c_i, ~c_(i+1), ..., ~c_n, ...>], where [c_(i+1), ..., c_n] are the classes
     of the class-overloads of [m] declared after the one for [c_i] (which take
     precedence over it);
   - its fallback signature, [(X: <@m, ...>, ...: any) -> ret] (whatever the name
     of the first parameter of [m] is), which covers the values the base
     signatures do not apply to, i.e. [<@m, ...>] (a class implies the method
     classes it implements, so these are the values of the classes that have
     a class-overload of [m], whatever their other classes are). The
     signatures of the class-overloads do not cover all of them, as
     [<@m, ~c_1, ..., ~c_n, ...>] is not empty. With it, the signatures of a
     method cover all the values its base signatures cover, and those of
     unknown classes (e.g. [dbl]) in particular. [ret] is the return type
     declared for [m], if any. Otherwise, it is the union of the return types
     of the signatures of the class-overloads (their type variables instantiated
     with their largest instance; [empty] if it has none), or [any] if one of its
     class-overloads has no signature or one that still contains label
     variables, or if type variables remain.
   A function that is not a method only has base signatures (whose first
   parameter is not restricted). Each kind only lists the signatures that
   could be converted to a type: the function signatures that still contain
   label variables are listed apart ([symbolic]).
   The type of the variable is the intersection of all its signatures but the
   fallback one, which is only used for its applications (cf. [Transform]). *)
val base : sigs -> GTy.t list
val defaults : sigs -> GTy.t list
val overloads_with_class : sigs -> (string * GTy.t) list
(* The signatures of the class-overloads, each with its class. *)
val fallback : sigs -> GTy.t list
(* The fallback signature (none if the function is not a method). *)
val all : sigs -> GTy.t list
(* All the signatures of the four kinds above. *)
val symbolic : sigs -> (origin * fsig) list
(* The signatures that still contain label variables, with their origin. *)
val inference_guard : sigs -> origin -> Ty.t option
(* When the arguments of an application must be inferred, the signatures of the
   given origin are only considered if its first argument certainly is of the
   type [inference_guard sigs origin] (always if [None]): the values without
   class-overload for the default method, and those of the class for a
   class-overload. *)
val generic : sigs -> name option
(* The name of the method they are the signatures of, if any. *)
type signature = SigTy of GTy.t | SigFun of fsig
val is_fun : signature -> bool
(* Whether it is the signature of a function. *)

type label = string
type arg_label = Positional | Named of label | Ell
type 'a arg = arg_label * 'a
val pp_label : Format.formatter -> label -> unit
val pp_arg : (Format.formatter -> 'a -> unit) -> Format.formatter -> 'a arg -> unit
val pp_arg_label : Format.formatter -> arg_label -> unit

type t

(* val simplify_tl : TyScheme.t -> TyScheme.t *)

val initial : t
val add_signature : ?origin:origin -> name:name -> Variable.t -> signature -> t -> t
(* [add_signature ~origin ~name v s t] adds the signature [s] to [v], a variable
   named [name], with the given origin ([Base] by default). The first parameter
   of the signature of a class-overload must already be restricted to its class
   (cf. [class_overload_sig]). The first parameter of [s] is restricted as
   described for [sigs]. If the type of [v] was inferred (cf.
   [set_from_tyscheme]) and is a function, it is kept as a base signature.
   @raise Failure if [s] is the signature of a class-overload and the method [name] has been declared with a
   return type (cf. [new_method]) that [s] does not comply with. *)
val complies : name -> signature -> t -> bool
(* [complies m s t] tells whether the signature [s] of a class-overload of the
   method [m] complies with the return type declared for [m], if any: whether
   [add_signature] accepts it (cf. [check_return_ty]). *)
val set_from_tyscheme : Variable.t -> TyScheme.t -> t -> t
(* The type of [v], a global variable, is restricted as a signature of its name
   would be. *)

val new_method : ?ret:GTy.t Lazy.t -> name -> t -> t
(* [new_method ~ret m t] declares that the functions named [m] (those of its
   namespace only, or the global ones if it has none) are methods, i.e.
   generics that dispatch on the class of their first argument, whether they
   have class-overloads or not. If set, [ret] is the return type of their
   class-overloads, whose signatures must return a subtype of it (contrarily to
   the base signatures). It must not contain type variables, and is only forced
   once [m] is given a type (or if it already is), when the classes it mentions
   have been declared (cf. [declare_classes]). If [m] is already declared, it
   has no effect but adding [ret] if [m] has no return type.
   @raise Failure if [m] (or its return type) has not been declared yet and [m]
   has already been given a type. If [m] has another return type that is not
   equivalent to [ret], the failure may be delayed until [m] is given a type. *)
val find_method : name -> t -> name option
(* [find_method m t] is the declared method [m] refers to, if any: [m] itself, or
   else the one an unqualified name reaches (cf. [search]), whether it has
   signatures or not. *)
val new_class_overload : name -> string -> t -> t
(* [new_class_overload m cls t] declares the class-overload of the method
   named [m] for the class [cls], after the ones already declared: [cls] will
   implement the method class of [m]. It has no effect if it already does.
   @raise Failure if [m] has not been declared as a method (cf. [new_method]),
   [cls] has already been declared (cf. [declare_classes]) or [m] given a type. *)
val declare_classes : t -> unit
(* Declares the classes of the class-overloads of [t] that have not been
   declared yet, with their methods. It must be called before any type
   mentioning these classes is built, and makes later class-overloads for them
   fail. *)
val dispatch_partition : name -> t -> Ty.t list
(* [dispatch_partition m t] partitions the R values of the first argument of an
   application of the generic [m] following its dispatch: [<~@m, ...>], then
   [<c_i, ~c_(i+1), ..., ~c_n, ...>] for each class-overload of [m], and the
   rest ([<@m, ...>] if it has none). It is empty if [m] is not a method. *)
val generic_of_default : name -> t -> name option
(* [generic_of_default str t] is the method [str] is the name of the default
   method of, if any: the method [m] refers to (cf. [find_method]) if [str] is
   [m.default]. The operators of R's [Ops] group generic have no default
   method. *)
val rsem_name : string -> string
(* The name Rsem gives to the R name of a function, e.g. [\[\].cls] for R's
   [\[.cls]: Rsem names the subset operators after their syntax. *)
val class_overload_sig : string -> fsig -> fsig
val class_overload_ty : string -> GTy.t -> GTy.t
val class_overload_arg : string -> Ty.t -> Ty.t
(* Restriction of the signature of a class-overload for the class [cls]: its
   first parameter is restricted to the values of class [cls]. [class_overload_arg]
   restricts the argument type of a function definition the same way. *)
val mem : Variable.t -> t -> bool
type kind = KFun | KVal | KAny
val kind : Variable.t -> t -> kind
(* [kind v t] tells whether the type of [v] is known to be a function ([KFun])
   or a non-function ([KVal]), without computing the type. For a variable
   declared with signatures, it is [KFun] (resp. [KVal]) when one of its base
   or method signatures is (an approximation of the kind of their
   intersection). It is [KAny] if [mem v t] is false. *)
val env : VarSet.t -> t -> Env.t
(* [env dom t] is the typing environment of the variables of [dom] (those of
   [dom] that [t] does not bind are left out). The types are simplified when
   stored, lazily: only those of the variables of [dom] are computed. *)
val get : Variable.t -> t -> TyScheme.t
(* @raise Not_found if [mem v t] is false. *)
val get_signatures : Variable.t -> t -> sigs option
val resolve_signature : Ty.t -> fsig -> GTy.t option
(* [resolve_signature arg s] resolves the label variables of [s] using the type
   [arg] of the argument the function is applied to. *)

val ns_find : string -> string -> t -> Variable.t option
(* [ns_find ns name t] is the variable R code reaches with [ns::name], if a
   signature has been declared for it. *)
val ns_var : string -> string -> t -> Variable.t * t
(* [ns_var ns name t] is the variable R code reaches with [ns::name], which is
   created, without any signature, if there is none. *)
val ns_add_signature : string -> string -> signature -> t -> t
(* [ns_add_signature ns name s t] declares [s] as a signature of [ns::name], in
   addition to the ones it already has. *)
val ns_import : ?names:string list -> ?except:string list -> string -> t -> t
(* [ns_import ns t] imports the names of the namespace [ns] (R's [import(ns)]),
   but those of [except]; [ns_import ~names ns t] imports [names] (R's
   [importFrom(ns, names...)]). As in R, an imported name is bound to the
   variable [ns::name] in the package's imports, which [search] looks into
   first, and a name imported again is bound to the last import. A name of
   [names] without a signature is bound to a variable without one, so that it
   is unbound rather than looked up further.
   The imports are a snapshot: [import(ns)] imports the names [ns] has at the
   time of the call. Call it after the signatures of [ns] are declared, and
   before the package is typed, in the order of the package's NAMESPACE. *)
val set_self : string -> t -> t
val self : t -> string option
(* The name of the package being typed: its own [pkg::name] reaches its
   top-level definitions (cf. [Scope.resolve_ns]). *)
val search : string -> t -> Variable.t option
(* [search name t] is the variable an unqualified [name] reaches when no
   top-level definition binds it: the one the package imports (cf.
   [ns_import]), or else the one of the first namespace of R's default search
   path (which ends with [base]) that declares [name]. *)
