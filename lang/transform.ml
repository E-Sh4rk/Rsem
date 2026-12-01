open Ast
open R_types
open Types
open Mlsem.Common
module GTy = Mlsem.Types.GTy
module TyScheme = Mlsem.Types.TyScheme
module MVariable = Mlsem.Lang.MVariable
module A = Mlsem.Lang.Ast
module SA = Mlsem.System.Ast
module TVar = Mlsem.Types.TVar
module RVar = Mlsem.Types.RVar

(* The primitive component of the mode an [NA] belongs to. *)
let prim_of_na_kind = function
  | NaLgl -> Builder.PLgl | NaInt -> Builder.PInt | NaDbl -> Builder.PDbl
  | NaClx -> Builder.PClx | NaChr -> Builder.PChr

let na_ty kind =
  let open Builder in
  let p = prim_of_na_kind kind in
  TDiff (TVec (Vec.Scalar p), TVec (Vec.Scalar (PHat p)))

let typeof_const c =
  let open Builder in
  let pack t =
    Builder.build_struct Builder.TIdMap.empty t (*|> Attr.mk_content_noattr*)
    |> Attr.mk_content_noclass
  in
  let nopack t = Builder.build_struct Builder.TIdMap.empty t in
  match c with
  | CNan -> TVec (Vec.Scalar PDbl) |> pack
  | CNa kind -> na_ty kind |> pack
  | CChr chr -> TVec (Vec.Scalar (PChr' chr)) |> pack
  | CDbl str ->
    begin try
      let i = int_of_string str in
      TVec (Vec.Scalar (PDbl' (Some i, Some i))) |> pack
    with Failure _ -> TVec (Vec.Scalar PDbl) |> pack end
  | CInt i -> TVec (Vec.Scalar (PInt' (Some i, Some i))) |> pack
  | CClx _ -> TVec (Vec.Scalar PClx) |> pack
  | CLgl b -> TVec (Vec.Scalar (PLgl' b)) |> pack
  | CNull -> TNull |> nopack
let typeof_const_comp c =
  let open Builder in
  let exact, ty = match c with
  | CNan -> false, TVec (Vec.Scalar PDbl)
  | CNa kind -> true, na_ty kind
  | CChr chr -> true, TVec (Vec.Scalar (PChr' chr))
  | CDbl str ->
    begin try
      let i = int_of_string str in
      true, TVec (Vec.Scalar (PNum' (Some i, Some i)))
    with Failure _ -> false, TVec (Vec.Scalar PAny) end
  | CInt i -> true, TVec (Vec.Scalar (PNum' (Some i, Some i)))
  | CClx _ -> false, TVec (Vec.Scalar PAny)
  | CLgl b -> true, TVec (Vec.Scalar (PLgl' b))
  | CNull -> true, TNull
  in
  exact, Builder.build Builder.TIdMap.empty ty

let sigs_of_fun env e =
  match snd e with
  | Id v when MetaEnv.mem v env ->
    MetaEnv.get_signatures v env |> Option.map (fun sigs -> v, sigs)
  | _ -> None

(* The intersection of all the (resolved) signatures of a function (cf.
   [MetaEnv.all]), projected on their content. It is computed once for each
   set of signatures (they are compared physically), rather than for each
   application: intersecting the many signatures of a generic with
   class-overloads (e.g. [+]) is expensive. *)
let resolved_conj =
  let cache = ref [] in
  fun (sigs:MetaEnv.sigs) ->
    match List.assq_opt sigs !cache with
    | Some ty -> ty
    | None ->
      let ty = MetaEnv.all sigs |> List.map (GTy.map Rstt.Attr.proj_content) |> GTy.conj in
      cache := (sigs, ty)::!cache ; ty

(* [first_arg_is ty arg] tells whether the first positional argument of the
   call-site type [arg] certainly is of type [ty], e.g. [<cls, ...>] for the
   values of class [cls]. It is not for an argument whose type is a type
   variable: only one built with the class (e.g. ['a<cls>]) is. *)
let first_arg_is ty arg =
  let open Rstt in
  let is_ty f = Ty.leq (Ty.F.get_descr f |> Ty.O.get |> fst) ty in
  match Arg.destruct arg with
  | [] -> false
  | atoms ->
    atoms |> List.for_all (function
      | Arg.CallSite { pos'=f::_ ; _ } -> is_ty f
      | Arg.CallSite _ | Arg.DefSite _ -> false)
  | exception _ -> false

(* The partition of the call-site arguments of an application of a variable with
   the signatures [sigs] following its dispatch, if it is a method (cf.
   [MetaEnv.generic]) and its first positional argument [pos] (cf.
   [ArgBuilder]) is passed: the arguments whose first positional one is in each part of
   [MetaEnv.dispatch_partition]. Each part has as many positional arguments
   as the call ([pos]), as a call-site argument keeps track of their number
   (an argument passed but absent differs from none passed). It is empty
   otherwise. *)
let dispatch_partition env sigs pos =
  match MetaEnv.generic sigs, pos with
  | None, _ | _, ([] | false::_) -> []
  | Some m, true::pos ->
    let open Rstt in
    let opt_any = Ty.F.mk_descr (Ty.O.optional Ty.any) in
    let others = List.map (Fun.const opt_any) pos in
    MetaEnv.dispatch_partition m env |> List.map (fun p ->
      Arg.mk' { pos'=Ty.F.mk_descr (Ty.O.required p)::others ; pos_tl'=opt_any ;
                named'=[] ; named_tl'=opt_any })

(* Arguments builder / Attr projector *)

module ArgBuilder = struct
  open Arg
  let split_at_index lst n =
    let rec aux acc next n =
      if n = 0 then List.rev acc, next
      else match next with
      | [] -> assert false
      | p::defs -> aux (p::acc) defs (n-1)
    in
    aux [] lst n
  let cons (pos,named,ell) lst =
    let rec extract_pos pos tys =
      match pos, tys with
      | [], tys -> [], tys
      | false::pos, tys ->
        let ps, tys = extract_pos pos tys in
        (Ty.F.mk_descr Ty.O.absent)::ps, tys
      | true::pos, ty::tys ->
        let ps, tys = extract_pos pos tys in
        (Ty.O.required ty |> Ty.F.mk_descr)::ps, tys
      | _, _ -> assert false
    in
    let rec extract_named named tys =
      match named, tys with
      | [], tys -> [], tys
      | (lbl, false)::named, tys ->
        let ns, tys = extract_named named tys in
        (lbl, Ty.F.mk_descr Ty.O.absent)::ns, tys
      | (lbl, true)::named, ty::tys ->
        let ns, tys = extract_named named tys in
        (lbl, Ty.O.required ty |> Ty.F.mk_descr)::ns, tys
      | _, _ -> assert false
    in
    let extract_ell ell tys =
      match ell, tys with
      | false, [] -> let abs = Ty.F.mk_descr Ty.O.absent in abs, abs
      | true, [ty] ->
        let dnf = destruct ty in
        let pos = dnf |> List.map (function
          | DefSite { pos_named ; pos_tl ; _ } -> pos_tl::(List.map snd pos_named) |> Ty.F.disj
          | CallSite { pos' ; pos_tl' ; _ } -> pos_tl'::pos' |> Ty.F.disj
        ) |> Ty.F.disj in
        let named = dnf |> List.map (function
          | DefSite { pos_named ; named_tl ; named ; _ } ->
            named_tl::(List.map snd pos_named)@(List.map snd named) |> Ty.F.disj
          | CallSite { named' ; named_tl' ; _ } -> named_tl'::(List.map snd named') |> Ty.F.disj
        ) |> Ty.F.disj in
        pos, named
      | _, _ -> assert false
    in
    let pos', lst = extract_pos pos lst in
    let named', lst = extract_named named lst in
    let pos_tl', named_tl' = extract_ell ell lst in
    mk' {pos';named_tl';pos_tl';named'}
  let cdom (pos,named,ell) ty =
    let rec extract_pos pos tys =
      match pos, tys with
      | [], _ -> []
      | false::pos, _::tys -> extract_pos pos tys
      | false::pos, [] -> extract_pos pos []
      | true::pos, ty::tys ->
        (ty |> Ty.F.get_descr |> Ty.O.get |> Ty.O.Atom.get)::extract_pos pos tys
      | true::pos, [] -> Ty.any::extract_pos pos []
    in
    let rec extract_named named fields =
      match named with
      | [] -> []
      | (_, false)::named -> extract_named named fields
      | (lbl, true)::named when List.mem_assoc lbl fields ->
        (List.assoc lbl fields |> Ty.F.get_descr |> Ty.O.get |> Ty.O.Atom.get)::extract_named named fields
      | (_, true)::named -> Ty.any::extract_named named fields
    in
    let extract_ell ell ty =
      match ell with
      | false -> []
      | true -> [ty]
    in
    destruct ty
    |> List.filter_map (fun a ->
      let pos', named', ell' =
        match a with
        | DefSite { pos_named ; pos_tl ; named ; named_tl } ->
          (List.map snd pos_named), named@pos_named,
            mk' { pos_tl'=pos_tl ; named_tl'=named_tl ; pos'=[] ; named'=[] }
        | CallSite { pos' ; pos_tl' ; named' ; named_tl' } -> pos', named',
            mk' { pos_tl' ; named_tl' ; pos'=[] ; named'=[] }
      in
      let args1 = extract_pos pos pos' in
      let args2 = extract_named named named' in
      let args3 = extract_ell ell ell' in
      let args = List.concat [args1 ; args2 ; args3] in
      let ty' = cons (pos,named,ell) args in
      if Ty.leq ty' ty then Some args else None
    )
end

module AttrProj = struct
  let pdom ty = Attr.mk_content ty
  let proj ty = Attr.proj_content ty
end

module AttrConstr = struct
  let cons tys =
    match tys with
    | [ty] -> (*Attr.mk_content_noattr ty*) Attr.mk_content_noclass ty
    | _ -> assert false
  let cdom ty =
    Attr.destruct ty
    |> List.filter_map (fun (ps,_) ->
      let content = ps |> List.map (fun a -> a.Attr.content) |> Ty.conj in
      let ty' = (*Attr.mk_content_noattr content*) Attr.mk_content_noclass content in
      if Ty.leq ty' ty then Some [content] else None
    )
end

(* Conversion to Mlsem AST *)

let rec rem_n_first n lst =
  match n, lst with
  | 0, lst -> lst
  | _, [] -> []
  | n, _::lst -> rem_n_first (n-1) lst

let ellipsis_var = MVariable.create Immut (Some "...")

let loop_body e =
  let e = Eid.unique (), A.Block (A.BLoop, e) in
  Eid.unique (), A.Loop e

(* The errors of the [Alt] expressions that encode the applications of
   functions with declared signatures, indexed by the id of the [Alt]. MLsem
   reports the failure of an [Alt] as an [UntypeableEncoding] error: the
   function registered for it converts this error into the application error
   it stands for, paired with the name of the function applied (cf.
   [alt_error]). *)
module EidTbl = Hashtbl.Make(Eid)
let alt_errors : (Mlsem.Lang.Error.t -> string * Mlsem.Lang.Error.t) EidTbl.t =
  EidTbl.create 256

(* The application error that the [UntypeableEncoding] error [err] stands for,
   with the name of the function applied, if it was raised on an [Alt]
   encoding an application (or on one of its copies). *)
let alt_error (err:Mlsem.Lang.Error.t) =
  match err.kind with
  | UntypeableEncoding ->
    Eid.eq_class err.eid |> Eid.Set.elements
    |> List.find_map (EidTbl.find_opt alt_errors)
    |> Option.map (fun f -> f err)
  | _ -> None

type cfg = { env : MetaEnv.t }

(* ===== Setting several classes =====

   The signatures of [class<-] and [structure] resolve a class given as a
   literal string (the label variable [#c]), but not a vector of them:
   [c("a", "b")] is a [CHR] whose strings are lost. The applications that set
   the classes to such a vector, written [c(...)] in the call or bound to a
   local variable, are thus rewritten into the application of an arrow built
   for these classes (cf. [encode_class_assignment]):
   - [class(x) <- c("a", "b")]: ['a<...> --> 'a<a, b>];
   - [class(x) <- c("a", oldClass(x))]: the classes are added to those of [x],
     ['a<`C> --> 'a<a, `C>];
   - [class(x) <- c("a", class(x))]: the same, but [class] gives the implicit
     class of a value without class attribute (e.g. ["numeric"]), which then
     becomes one of its classes: ['a<> --> 'a<a, ...>].
   The same for [oldClass<-] and the [class] argument of [structure].
*)

type class_elt = CLit of string | COwn of [ `Old | `Implicit ]

(* The variables of base R that [v] can be, compared physically. *)
let is_base cfg name v =
  match MetaEnv.ns_find "base" name cfg.env with
  | Some v' -> Variable.equal v v'
  | None -> false

(* The classes of [v], the vector a class is set to.
   If using classes from class call, [target] is the variable we 
   take the classes from. 
   [consts] gives the classes of the local variables bound to such a vector
   of literals. *)
let class_vector cfg consts target (v:Ast.e) =
  let own (e:Ast.e) =
    match target, snd e with
    | Some x, Call ((_, Id f), [(MetaEnv.Positional, Some (_, Id x'))])
      when Variable.equal x x' ->
      if is_base cfg "class" f then Some (COwn `Implicit)
      else if is_base cfg "oldClass" f then Some (COwn `Old)
      else None
    | _ -> None
  in
  let elt (e:Ast.e) =
    match snd e with
    | Const (CChr str) -> Some (CLit str)
    | _ -> own e
  in
  match snd v with
  | Call ((_, Id c), (_::_ as args)) when is_base cfg "c" c ->
    let elts = args |> List.map (function
      | MetaEnv.Positional, Some e -> elt e
      | _ -> None) in
    if List.for_all Option.is_some elts then Some (List.map Option.get elts) else None
  | Id v -> VarMap.find_opt v consts |> Option.map (List.map (fun s -> CLit s))
  | _ -> None

(* The type of the operation setting the classes [elts] on a value: with
   ['a] the value and [`C] its classes,
   - ['a<...> --> 'a<lits>] without the classes of the value;
   - ['a<`C> --> 'a<lits, `C>] with them ([oldClass(x)]);
   - [('a<`C> & ~<>) --> 'a<lits, `C>) & ('a<> --> 'a<lits, ...>)] with
     them or its implicit class ([class(x)]). *)
let class_setter elts =
  let open Rstt in
  let lits = elts |> List.filter_map (function CLit s -> Some s | COwn _ -> None)
             |> List.sort_uniq String.compare in
  let own = elts |> List.filter_map (function COwn k -> Some k | CLit _ -> None) in
  let a = Builder.TVar (Var.mk "a") and c = RowVar.mk "C" in
  let classes pos tail =
    Builder.CClasses { Classes.pos = List.map (fun s -> Classes.L (Classes.Class s, [])) pos ;
                       neg = [] ; unk = [] ; tail } in
  let attr content classes = Builder.TAttr { Attr.content ; classes ; attrs = Builder.TAny } in
  let exactly = Classes.Tail (Classes.AbsentOr, []) in
  let row = Classes.Tail (Classes.Exactly, [[c], []]) in
  let ty =
    match own with
    | [] -> Builder.TCArrow (attr a Builder.CAny, attr a (classes lits exactly))
    | ks when List.mem `Implicit ks ->
      let classed = Builder.TCap (attr a (classes [] row), Builder.TNeg (attr Builder.TAny (classes [] exactly))) in
      Builder.TCap (Builder.TCArrow (classed, attr a (classes lits row)),
                    Builder.TCArrow (attr a (classes [] exactly), attr a (classes lits Classes.Unknown)))
    | _ -> Builder.TCArrow (attr a (classes [] row), attr a (classes lits row))
  in
  Defs.build ty |> Defs.gen

(* The local variables declared in [e] with their classes. 
  The parameters and the variables
   of the loops are left out, as they are bound otherwise. *)
let class_consts cfg (e:Ast.e) =
  let assigns = ref VarMap.empty and locals = ref VarSet.empty and excluded = ref VarSet.empty in
  let exclude v = excluded := VarSet.add v !excluded in
  let collect ((_, e') as e : Ast.e) =
    (match e' with
     | VarAssign (v, rhs) ->
       let rhss = VarMap.find_opt v !assigns |> Option.value ~default:[] in
       assigns := VarMap.add v (rhs::rhss) !assigns
     | Declare (v, _) -> locals := VarSet.add v !locals
     | Let (v, _, _) | For (Some v, _, _) -> exclude v
     | Function (ps, _) ->
       ps |> List.iter (function NoDefault v | Default (v, _) -> exclude v | Ellipsis -> ())
     | _ -> ()) ;
    e
  in
  ignore (Ast.map collect e) ;
  VarMap.fold (fun v rhss consts ->
    match rhss with
    | [rhs] when VarSet.mem v !locals && not (VarSet.mem v !excluded) ->
      (match class_vector cfg VarMap.empty None rhs with
       | Some elts -> VarMap.add v (elts |> List.filter_map (function CLit s -> Some s | COwn _ -> None)) consts
       | None -> consts)
    | _ -> consts) !assigns VarMap.empty

(* The value [x] and the classes [elts] an application [f(args)] sets, if it
   sets them to a vector [class_vector] knows.
   A single literal is left to the signatures is already handled by signatures
in sigs/base.R, which use the label variables. *)
let class_assignment cfg consts (f:Ast.e) args =
  let target (x:Ast.e) = match snd x with Id v -> Some v | _ -> None in
  let known x v =
    match snd v with
    | Const _ -> None
    | _ -> class_vector cfg consts (target x) v |> Option.map (fun elts -> x, elts)
  in
  match snd f with
  | Id fv when is_base cfg "class<-" fv || is_base cfg "oldClass<-" fv ->
    begin match args with
    | [(MetaEnv.Positional, Some x); ((MetaEnv.Positional | Named ("v" | "value")), Some v)] ->
      known x v
    | _ -> None
    end
  | Id fv when is_base cfg "structure" fv ->
    let is_class = function MetaEnv.Named "class", Some _ -> true | _ -> false in
    begin match List.partition is_class args with
    | [(_, Some v)], rest ->
      let data, others = match rest with
        | (MetaEnv.Positional, Some x)::others -> Some x, others
        | _ -> None, rest in
      begin match data, others with
      | Some x, [] -> known x v
      | Some x, _ ->
        (* The classes of [x] are those of [.Data]. *)
        known x v |> Option.map (fun (_, elts) -> (Eid.unique (), Call (f, rest)), elts)
      | None, _ -> None
      end
    | _ -> None
    end
  | _ -> None

(* ===== Rewritings =====

   A rewriting recognizes a specific pattern at the root of an expression and
   replaces it by an equivalent expression whose encoding is better typed.
   [r cfg prog] is the rewriting [r] for the expression [prog] being converted
   by [to_mlsem]: it is computed once for [prog] (partial application), which
   can thus be analysed beforehand (cf. [encode_class_assignment]). It is then
   applied to the root of each sub-expression of [prog], before its conversion,
   giving [None] if it does not recognize it. A rewriting must not give an
   expression that it recognizes again. *)

type rewriting = cfg -> Ast.e -> Ast.e -> Ast.e option

(* [e == c] and [e != c], for a constant [c], are type tests on [e]. *)
let recognize_const_comparison : rewriting = fun _ _ e ->
  match e with
  | id, (Binop (v, e, (_, Const c)) | Binop (v, (_, Const c), e))
    when Variable.equal v Defs.BuiltinOp.eq ->
    let exact, ty = typeof_const_comp c in
    Some (id, TyCheck { e ; ty ; sufficient=exact ; necessary=true })
  | id, (Binop (v, e, (_, Const c)) | Binop (v, (_, Const c), e))
    when Variable.equal v Defs.BuiltinOp.neq ->
    let exact, ty = typeof_const_comp c in
    Some (id, TyCheck { e ; ty=Ty.neg ty ; sufficient=true ; necessary=exact })
  | _ -> None

(* [e1 && e2] is [if (e1) (if (e2) TRUE else FALSE) else FALSE], and
   [e1 || e2] is [if (e1) TRUE else (if (e2) TRUE else FALSE)]: the inner [if]
   coerces [e2] to a logical scalar.
   Limitation: [NA] is not modelled. [tobool] maps it to [TRUE | FALSE], so e.g.
   [TRUE && NA] gets type [TRUE | FALSE] while R evaluates it to [NA]. *)
let encode_short_circuit : rewriting = fun _ _ e ->
  let tt () = Eid.unique (), Const (CLgl true) in
  let ff () = Eid.unique (), Const (CLgl false) in
  let coerce e = Eid.unique (), Ite (e, tt (), ff ()) in
  match e with
  | id, Binop (v, e1, e2) when Variable.equal v Defs.BuiltinOp.and_ ->
    Some (id, Ite (e1, coerce e2, ff ()))
  | id, Binop (v, e1, e2) when Variable.equal v Defs.BuiltinOp.or_ ->
    Some (id, Ite (e1, tt (), coerce e2))
  | _ -> None

(* The applications setting several classes (cf. [class_assignment]) are the
   application of [class_setter] to the value whose classes are set. *)
let encode_class_assignment : rewriting = fun cfg prog ->
  let consts = class_consts cfg prog in
  function
  | id, Call (f, args) ->
    class_assignment cfg consts f args |> Option.map (fun (x, elts) ->
      id, CustomApp { name="classes" ; ty=class_setter elts ; e=x })
  | _ -> None

let rewritings = [ recognize_const_comparison ; encode_short_circuit ; encode_class_assignment ]

(* The rewriting of the root of the sub-expressions of [prog]: the first
   rewriting that recognizes it is applied, until none does. *)
let rewrite cfg prog =
  let rs = rewritings |> List.map (fun r -> r cfg prog) in
  let rec aux e =
    match List.find_map (fun r -> r e) rs with
    | Some e -> aux e
    | None -> e
  in
  aux

let to_mlsem (cfg:cfg) e =
  let rewrite = rewrite cfg e in
  let rec aux e =
    let (eid, e) = rewrite e in
    match e with
    | Const c -> eid, A.Value (typeof_const c |> GTy.mk)
    | Id v -> eid, A.Var v
    | Declare (v,e) -> eid, A.Declare ([Ty.any], v, aux e)
    | Let (v, e1, e2) -> eid, A.Let ([Ty.any], v, aux e1, aux e2)
    | VarAssign (v, e) -> eid, A.VarAssign (v, aux e)
    | Unop (v,e) -> aux (eid, Call ((Eid.unique (), Id v), [(Positional, Some e)]))
    | Binop (v,e1,e2) ->
      aux (eid, Call ((Eid.unique (), Id v), [(Positional, Some e1);(Positional, Some e2)]))
    | Call (f, args) ->
      let rec parse_args args =
        match args with
        | [] -> [],[],false,[]
        | (lbl,e)::args ->
          let (pos,named,ell,es) = parse_args args in
          begin match lbl,e with
          | MetaEnv.Positional, Some e -> true::pos,named,ell,(MetaEnv.Positional,e)::es
          | MetaEnv.Positional, None -> false::pos,named,ell,es
          | Named lbl, Some e when pos=[] -> [],(lbl,true)::named,ell,(MetaEnv.Named lbl, e)::es
          | Named lbl, None when pos=[] -> [],(lbl,false)::named,ell,es
          | Named _, _ -> failwith "Unsupported positional argument after a named one."
          | Ell, Some e when pos=[] && named=[] && not ell -> [],[],true,(MetaEnv.Ell, e)::es
          | Ell, None when pos=[] && named=[] && not ell -> [],[],false,es
          | Ell, _ -> failwith "Unsupported argument after an ellipsis."
          end
      in
      (* Named arguments match by name: they are moved between the positional
         arguments and the ellipsis, the order [parse_args] expects. *)
      let reorder args =
        let rec split seen_ell args =
          match args with
          | [] -> [],[],[]
          | ((MetaEnv.Positional, _) as a)::args ->
            if seen_ell then failwith "Unsupported positional argument after an ellipsis." ;
            let (p,n,e) = split seen_ell args in (a::p,n,e)
          | ((MetaEnv.Named _, _) as a)::args ->
            let (p,n,e) = split seen_ell args in (p,a::n,e)
          | ((MetaEnv.Ell, _) as a)::args ->
            if seen_ell then failwith "Unsupported argument after an ellipsis." ;
            let (p,n,e) = split true args in (p,n,a::e)
        in
        let (p,n,e) = split false args in p @ n @ e
      in
      let (pos,named,ell,args) = parse_args (reorder args) in
      let es = args |> List.map snd |> List.map aux in
      (* Arg def is not generalized because it makes the Alt encoding slower. *)
      let arg_def = Eid.unique (), A.Constructor
        (CCustom { cname="cargs" ; cgen=false ;
          cdom=ArgBuilder.cdom (pos,named,ell) ;
          cons=ArgBuilder.cons (pos,named,ell) }, es) in
      (* let arg_def = Eid.unique (), A.Constructor (SA.Normalize, [arg_def]) in *)
      let varg = MVariable.create Immut None in
      let arg = Eid.unique (), A.Var varg in
      let e =
        match sigs_of_fun cfg.env f with
        | None -> (* First-class function *)
          let f = Eid.refresh (fst f), A.Projection
            (PCustom { pname="pfun" ; pgen=true ; pdom=AttrProj.pdom ; proj=AttrProj.proj }, aux f) in
          Eid.refresh eid, A.App (f, arg)
        | Some (v, sigs) -> (* Top-level function *)
          (* The application of a function with declared signatures (cf.
             [MetaEnv.sigs] for their kinds) is encoded as an alternative
             between:
             - in checking mode (no inference variable in the type of the
               argument, cf. [amask]), all the signatures at once: their
               intersection, i.e. base signatures, signatures of the default
               method and of the class-overloads, and fallback signature (plus
               the symbolic signatures, resolved for the type of the argument);
             - in inference mode, each signature alone: the base signatures,
               the fallback signature, the signatures of the class-overloads
               for the classes the first argument certainly has, and those of
               the default method if it certainly has none with a
               class-overload (cf. [MetaEnv.inference_guard]). The default
               method is left out otherwise, and only the base signatures stand
               for it. The other class-overloads are left out too, the fallback
               signature standing for them: when the class of the
               argument is unknown (e.g. a type variable), considering all
               of them would make the inference blow up, the methods of a
               generic being many (e.g. [+]). The successful alternatives
               are intersected, so that the fallback signature only matters
               when no class-overload applies.
             The fallback signature covers the values the base signatures do
             not apply to (cf. [MetaEnv.sigs]): an argument whose classes are
             unknown (e.g. [dbl]) is thus covered, its values of a class with a
             method being given the return type of the fallback signature. *)
          let proj = GTy.map Rstt.Attr.proj_content in
          let arg_ty ?(v=varg) env =
            Env.find_opt v env |> Option.map (fun ts -> TyScheme.get ts |> snd |> GTy.ub) in
          (* The label variables of a symbolic signature are resolved using the
             type of the argument the function is applied to. *)
          let resolve_ty ?v env fsig =
            arg_ty ?v env |> Option.map (fun aty -> MetaEnv.resolve_signature aty fsig)
            |> Option.join |> Option.map proj
          in
          (* The signatures whose domain is disjoint from the type of the
             argument play no part in the application: they are left out of
             the intersection, which makes the applications of a generic with
             class-overloads to an argument of known class much faster. If
             none is left, the application fails: all are kept, for the
             error to be reported. *)
          let all_tys = MetaEnv.all sigs |> List.map proj in
          let resolved ?v env =
            let applicable =
              match arg_ty ?v env with
              | None -> all_tys
              | Some aty ->
                all_tys |> List.filter (fun ty ->
                  Ty.cap (GTy.lb ty |> Mlsem_types.Arrow.domain) aty |> Ty.is_empty |> not)
            in
            if List.length applicable = List.length all_tys || applicable = []
            then resolved_conj sigs
            else GTy.conj applicable
          in
          (* In checking mode, the argument is partitioned following the
             dispatch of the generic, if it is a method (cf.
             [MetaEnv.dispatch_partition]): the class of its first positional
             argument. Each part is typed apart, with only the signatures
             whose domain is not disjoint from it (cf. [resolved]), which
             avoids the intersection of all of them when the class of the
             argument is unknown (e.g. [dbl]). *)
          let partition = dispatch_partition cfg.env sigs pos in
          let varg' = if partition = [] then varg else MVariable.create Immut None in
          let alt_default =
            Eid.refresh eid, A.Operation (SA.OCustom { oname="app" ; ofun=(fun env ->
              let symbolic = MetaEnv.symbolic sigs |> List.map snd
                             |> List.filter_map (resolve_ty ~v:varg' env) in
              (resolved ~v:varg' env)::symbolic |> GTy.conj |> TyScheme.mk_poly
              ) ; ogen=false }, (Eid.unique (), A.Var varg'))
          in
          let alt_default =
            if partition = [] then alt_default
            else Eid.unique (), A.Let (partition, varg', arg, alt_default)
          in
          (* Whether the signatures of a given origin are considered in
             inference mode, for an argument of type [aty]. *)
          let considered aty origin =
            match MetaEnv.inference_guard sigs origin with
            | None -> true
            | Some ty -> first_arg_is ty aty
          in
          (* The alternatives of the inference mode, each with its origin. *)
          let alt ofun = Eid.refresh eid, A.Operation (SA.OCustom { oname="app" ; ofun ; ogen=false }, arg) in
          let alt_ty ty = alt (Fun.const (proj ty |> TyScheme.mk_poly)) in
          (* The union of the base signatures (and of those of the default method,
             if they are considered) whose domain is not disjoint from the
             argument: [d_1|...|d_n -> cd_1|...|cd_n], [cd_i] being
             the codomain of the signature [i] on its domain [d_i]. It is
             weaker than their intersection, but applies to an argument that
             no signature alone covers (e.g. [INT1 | LGL1 | 'a] for
             [is.numeric]). Only the known part of the argument is considered
             (its inference variables being replaced by [empty]), with which
             every domain would intersect. The alternative is left out (an
             arrow that does not apply) when this part is covered by a single
             domain, or intersects fewer than two of them: the other
             alternatives then suffice. *)
          let alt_union = alt (fun env ->
            let open Mlsem_types in
            let aty = arg_ty env |> Option.value ~default:Ty.any in
            let defaults = if considered aty Default then MetaEnv.defaults sigs else [] in
            let aty = TVOp.bot_instance (TVOp.all_vars KNoInfer) aty in
            MetaEnv.base sigs@defaults |> List.map proj |> GTy.mapl (fun tys ->
              let doms = tys |> List.map Arrow.domain in
              let dcds = List.combine tys doms |> List.filter_map (fun (ty, d) ->
                if Ty.cap d aty |> Ty.is_empty then None
                else Some (d, Arrow.apply ty d)) in
              if List.length dcds < 2 || List.exists (Ty.leq aty) doms
              then Arrow.mk Ty.empty Ty.any
              else Arrow.mk (List.map fst dcds |> Ty.disj) (List.map snd dcds |> Ty.disj))
            |> TyScheme.mk_poly) in
          let alts =
            (MetaEnv.Base, alt_union)::
            (MetaEnv.base sigs@MetaEnv.fallback sigs |> List.map (fun ty -> MetaEnv.Base, alt_ty ty))
            @(MetaEnv.defaults sigs |> List.map (fun ty -> MetaEnv.Default, alt_ty ty))
            @(MetaEnv.overloads_with_class sigs
              |> List.map (fun (cls, ty) -> MetaEnv.Overload cls, alt_ty ty))
            @(MetaEnv.symbolic sigs |> List.map (fun (origin, fsig) -> origin, alt (fun env ->
                resolve_ty env fsig |> Option.value ~default:GTy.any |> TyScheme.mk_poly)))
          in
          let amask env =
            let open Mlsem_types in
            let arg = if Env.mem varg env then Env.find varg env else TyScheme.mk_mono GTy.any in
            if MVarSet.subset (TyScheme.fv arg) (TVOp.all_vars KNoInfer)
            then true::List.map (Fun.const false) alts
            else
              let aty = TyScheme.get arg |> snd |> GTy.ub in
              false::(alts |> List.map (fun (origin, _) -> considered aty origin))
          in
          let amask_default = true::List.map (Fun.const false) alts in
          let name = Format.asprintf "%a" Variable.pp v in
          (* The failure of the [Alt] is that of the application of the
             intersection of the signatures (its first alternative). *)
          let aerror (err:Mlsem.Lang.Error.t) =
            let symbolic = MetaEnv.symbolic sigs |> List.map snd
                           |> List.filter_map (resolve_ty err.env) in
            let fn = (resolved err.env)::symbolic |> GTy.conj |> GTy.lb in
            let arg = arg_ty err.env |> Option.value ~default:Ty.any in
            name, { err with kind=UntypeableApp { fn ; arg } }
          in
          let settings = { SA.aname=name ; amask ; amask_default } in
          let alt_eid = Eid.refresh eid in
          EidTbl.replace alt_errors alt_eid aerror ;
          alt_eid, A.Alt (settings, alt_default::List.map snd alts)
      in
      eid, A.Let ([], varg, arg_def, e)
    | Ite (e, e1, e2) ->
      let e = aux e in
      let e = Eid.refresh (fst e), A.Operation (Defs.tobool_op, e) in
      eid, A.Ite (e, Defs.test_type, aux e1, aux e2)
    | While (e, e') ->
      let e = aux e in
      let e = Eid.refresh (fst e), A.Operation (Defs.tobool_op, e) in
      eid, A.While (e, Defs.test_type, aux e')
    | For (None, e, e') ->
      let e, e' = aux e, aux e' in
      let e' = loop_body e' in
      eid, A.Seq (e, e')
    | For (Some v, e, e') ->
      let ev = MVariable.create Immut None in
      let e, e' = aux e, aux e' in
      let ev' = Eid.unique (), A.Var ev in
      let lkp = Eid.refresh (fst e), A.Operation (Defs.extract_op, ev') in
      let assignment = Eid.refresh (fst e), A.VarAssign (v, lkp) in
      let e' = Eid.unique (), A.Seq (assignment, e') in
      let e' = loop_body e' in
      eid, A.Let ([Ty.any], ev, e, e')
    | Repeat e ->
      (* The body runs at least once, but a [Loop] (any number of times) is a
         sound approximation of it. *)
      eid, snd (loop_body (aux e))
    | TyCheck {e;ty;necessary;sufficient} ->
      let e = aux e in
      let tt, ff = typeof_const (CLgl true) |> GTy.mk, typeof_const (CLgl false) |> GTy.mk in
      let bb = Eid.unique (), A.Value (GTy.cup tt ff) in
      let tt = Eid.unique (), A.Value tt in
      let ff = Eid.unique (), A.Value ff in
      eid, A.Ite (e, ty, (if sufficient then tt else bb), (if necessary then ff else bb))
    | CustomApp {name;ty;e} ->
      eid, A.Operation (SA.OCustom { oname=name ; ofun=Fun.const ty ; ogen=false }, aux e)
    | Function (ps, e) ->
      let has_ell = List.mem Ellipsis ps in
      let rec treat_params only_nopos ps =
        match ps with
        | [] -> [], []
        | Ellipsis::_ when only_nopos -> failwith "Invalid parameter layout"
        | Ellipsis::ps -> treat_params true ps
        | (NoDefault v)::ps ->
          let pos, nopos = treat_params only_nopos ps in
          let ty = TVar.mk KInfer (Variable.get_name v) |> TVar.typ |> Ty.O.required |> Ty.F.mk_descr in
          let res = (v, None, ty) in
          if only_nopos then pos, res::nopos else res::pos, nopos
        | (Default (v,e))::ps ->
          let pos, nopos = treat_params only_nopos ps in
          let ty = TVar.mk KInfer (Variable.get_name v) |> TVar.typ |> Ty.O.required |> Ty.F.mk_descr in
          let ty' = RVar.mk KInfer (Variable.get_name v) |> RVar.fty in
          let ty' = Ty.F.cap ty' (Ty.O.absent |> Ty.F.mk_descr) in
          let res = (v, Some e, Ty.F.cup ty ty') in
          if only_nopos then pos, res::nopos else res::pos, nopos
      in
      let pos, nopos = treat_params false ps in
      let pos_named = pos |> List.map (fun (v,_,ty) -> Variable.get_name v |> Option.get, ty) in
      let named = nopos |> List.map (fun (v,_,ty) -> Variable.get_name v |> Option.get, ty) in
      let add_let v def e =
        (* Generalizing default parameters may complexify the inference. *)
        let e = Eid.unique (), A.Constructor (SA.NoGen, [e]) in
        Eid.unique (), A.Let ([Ty.any], v, (Eid.unique (), def), e)
      in
      let add_def e (v,o,fty) =
        let open Mlsem_types in
        let lbl = Labels.named (Variable.get_name v |> Option.get) |> Record.from_label in
        let ty = Record.mk' (FTy.of_oty (Ty.empty, true)) [lbl, fty] in
        let ty = Eid.unique (), A.Value (GTy.mk ty) in
        let e' = A.Projection (SA.PiFieldOpt lbl, ty) in
        match o with
        | Some e_default ->
          let e' = Eid.unique (), e' in
          let tau = Record.mk' (FTy.of_oty (Ty.empty, true)) [lbl, FTy.of_oty (Ty.any, false)] in
          let exc = Eid.unique (), A.Exc in
          let e_default = Eid.unique (),
          A.Constructor (SA.Ternary tau, [ty ; exc ; aux e_default]) in
          let e' = A.Constructor (SA.Join 2, [ e'; e_default ]) in
          add_let v e' e
        | None -> add_let v e' e
      in
      (* Default values are evaluated lazily, so they can refer to any parameter
         ([function(fill = if (na.pad) NA, na.pad = FALSE)]): parameters are bound
         in dependency order (the first one outermost), falling back to the
         declaration order for cycles. *)
      let deps (_,o,_) =
        let vs = ref VarSet.empty in
        let collect ((_,e') as e) =
          (match e' with Id v -> vs := VarSet.add v !vs | _ -> ()) ; e in
        Option.iter (fun e -> ignore (Ast.map collect e)) o ;
        !vs
      in
      let rec sort ps =
        match ps with
        | [] -> []
        | ps ->
          let vars = ps |> List.map (fun (v,_,_) -> v) |> VarSet.of_list in
          let ready (v,_,_ as p) = VarSet.inter (deps p) (VarSet.remove v vars) |> VarSet.is_empty in
          let p = match List.find_opt ready ps with Some p -> p | None -> List.hd ps in
          p::sort (List.filter ((!=) p) ps)
      in
      let e = List.fold_right (fun p e -> add_def e p) (sort (pos@nopos)) (aux e) in
      let pos_tl, named_tl, e =
        if has_ell
        then
          let pos_tl = TVar.mk KInfer (Some "_ell") |> TVar.typ |> Ty.O.optional |> Ty.F.mk_descr in
          let named_tl = RVar.mk KInfer (Some "_ell") |> RVar.fty in
          (* [...] never holds a named argument matching a formal: excluding them keeps
             the named part of [ellty] depending on [named_tl] at the same labels as [pty]. *)
          let named' = (pos_named@named) |> List.map (fun (str,_) -> str, Ty.F.mk_descr Ty.O.absent) in
          let ellty = Arg.mk' {pos'=[];named';pos_tl'=pos_tl;named_tl'=named_tl} in
          pos_tl, named_tl, add_let ellipsis_var (A.Value (GTy.mk ellty)) e
        else let abs = Ty.F.mk_descr Ty.O.absent in abs, abs, e
      in
      let pty = Arg.mk { named;pos_named;pos_tl;named_tl } in
      let lambda = Eid.refresh eid, A.Lambda ([], Some (GTy.mk pty), MVariable.create Immut None, e) in
      eid, A.Constructor
        (CCustom { cname="cattr" ; cgen=true ; cdom=AttrConstr.cdom ; cons=AttrConstr.cons }, [lambda])
    | Seq (e1, e2) -> eid, A.Seq (aux e1, aux e2)
    | Return e -> eid, A.Return (match e with Some e -> aux e | None -> Eid.unique (), A.Void)
    | Local e ->
      (* Neither [return] nor [break]/[next] cross it: [break] and [next] are an
         error there, which the [BLoop] block makes them (they yield no value). *)
      let e = Eid.unique (), A.Block (A.BLoop, aux e) in
      eid, A.Block (A.BFun, e)
    | Break -> eid, A.Break | Next -> eid, A.Break
    | Dots -> eid, A.Var ellipsis_var
    | DotsN _ ->
      let e = Eid.unique (), A.Var ellipsis_var in
      eid, (A.Operation (Defs.flattell_op, e))
  in
  aux e

(* The function definition [e], as encoded by [to_mlsem], without its body (it
   is replaced by a value of type [any]), and the type of its argument. [None]
   if [e] is not a function definition. *)
let fun_header (id,e) =
  match e with
  | SA.Constructor (c, [lid, SA.Lambda (Some pty, v, (bid,_))]) ->
    let body = bid, SA.Value GTy.any in
    Some ((id, SA.Constructor (c, [lid, SA.Lambda (Some pty, v, body)])), pty)
  | _ -> None

(* The function definition [e], as encoded by [to_mlsem], with the type of its
   argument mapped by [f]. [e] is returned unchanged if it is not a function
   definition. *)
let map_fun_arg f (id,e) =
  match e with
  | SA.Constructor (c, [lid, SA.Lambda (Some pty, v, body)]) ->
    id, SA.Constructor (c, [lid, SA.Lambda (Some (GTy.map f pty), v, body)])
  | _ -> id, e

let to_mlsem cfg e =
  to_mlsem cfg e |> Mlsem.Lang.Transform.transform
