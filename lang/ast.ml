(*
TODO:
- Signatures to only consider in non-inference mode
- Error localization
- Possibility to write a type signature (+).class1.class2 for binary operators
- Constrained polymorphism, e.g.: (x:'a) -> int where f('a):lgl
- Add more features to FunSig for label polymorphism
*)

open Mlsem.Common
module MVariable = Mlsem.Lang.MVariable

type na_kind = NaLgl | NaInt | NaDbl | NaClx | NaChr
[@@deriving show]

type const =
| CNan
| CNa of na_kind
| CChr of string
| CDbl of string
| CInt of int
| CClx of string
| CLgl of bool
| CNull
[@@deriving show]

type e' =
| Const of const
| Id of Variable.t
| Declare of Variable.t * e
| Let of Variable.t * e * e
| VarAssign of Variable.t * e
| Unop of Variable.t * e
| Binop of Variable.t * e * e
| Call of e * e option MetaEnv.arg list
| Ite of e * e * e
| While of e * e
| For of Variable.t option * e * e
| Repeat of e
| TyCheck of { e:e ; ty:Mlsem.Types.Ty.t; necessary:bool; sufficient:bool }
(* The application to [e] of an operation of type [ty], named [name]: it stands
   for an expression whose type is better described by [ty] than by its
   encoding (cf. the rewritings in transform.ml). *)
| CustomApp of { name:string ; ty:Mlsem.Types.TyScheme.t ; e:e }
| Function of param list * e
| Seq of e * e
| Return of e option | Break | Next
(* A body that [return] leaves, as the one of [local]: it is evaluated by [eval],
   which [return] returns from, without being a function. Contrarily to the body
   of a loop, [break] and [next] cannot leave it. *)
| Local of e
| Dots | DotsN of int
[@@deriving show]
and param = NoDefault of Variable.t | Default of Variable.t * e | Ellipsis
[@@deriving show]
and e = Eid.t * e'
[@@deriving show]

let map f e =
  let rec aux (id,e) =
    let e =
      match e with
      | Const _ | Id _ | Dots | DotsN _ | Break | Next -> e
      | Declare (v, e) -> Declare (v, aux e)
      | Let (v, e1, e2) -> Let (v, aux e1, aux e2)
      | VarAssign (v, e) -> VarAssign (v, aux e)
      | Unop (v, e) -> Unop (v, aux e)
      | Binop (v, e1, e2) -> Binop (v, aux e1, aux e2)
      | Call (e, args) -> Call (aux e, List.map (fun (l,e) -> l, Option.map aux e) args)
      | Ite (e,e1,e2) -> Ite (aux e, aux e1, aux e2)
      | While (e, e') -> While (aux e, aux e')
      | For (vo, e, e') -> For (vo, aux e, aux e')
      | Repeat e -> Repeat (aux e)
      | TyCheck {e;ty;necessary;sufficient} -> TyCheck {e=aux e ; ty ; necessary ; sufficient}
      | CustomApp {name;ty;e} -> CustomApp {name ; ty ; e=aux e}
      | Function (ps, e) ->
        let aux' = function
        | NoDefault v -> NoDefault v
        | Default (v,e) -> Default (v, aux e)
        | Ellipsis -> Ellipsis
        in
        Function (List.map aux' ps, aux e)
      | Seq (e1,e2) -> Seq (aux e1, aux e2)
      | Return eo -> Return (Option.map aux eo)
      | Local e -> Local (aux e)
    in
    f (id,e)
  in
  aux e
