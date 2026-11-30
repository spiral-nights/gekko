import glance
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import lower/ir.{
  type IrCallArg, type IrClause, type IrExpr, type IrFunction, type IrModule,
  type IrParam, type IrPatArg, type IrPattern, type IrStmt, type IrType,
  type IrTypeDef, type IrVariant, type IrVariantField, IrAbort, IrAddFloat,
  IrAddInt, IrAnd, IrBinOp, IrBitString, IrBlock, IrBool, IrBreak, IrCall,
  IrCallArg, IrClause, IrConstructor, IrContinue, IrDivFloat, IrDivInt, IrEcho,
  IrEq, IrFloat, IrForLoop, IrFunction, IrGtEqFloat, IrGtEqInt, IrGtFloat,
  IrGtInt, IrInt, IrList, IrLtEqFloat, IrLtEqInt, IrLtFloat, IrLtInt, IrMatch,
  IrModule, IrMultFloat, IrMultInt, IrNegateBool, IrNegateInt, IrNotEq, IrOr,
  IrParam, IrPatArg, IrPatAs, IrPatDiscard, IrPatTuple, IrPatUnit, IrPatVar,
  IrPatVariant, IrRemInt, IrStmtAssert, IrStmtExpr, IrStmtGuard, IrStmtLet,
  IrString, IrStringConcat, IrSubFloat, IrSubInt, IrTuple, IrTupleIndex,
  IrTypeBitArray, IrTypeBool, IrTypeDouble, IrTypeFn, IrTypeInt64, IrTypeList,
  IrTypeNamed, IrTypeResult, IrTypeString, IrTypeTuple, IrTypeUnit, IrTypeVar,
  IrUnit, IrVar, IrVariant, IrVariantField,
}
import lower/ir_util

type TargetSpec {
  TargetSelf(params: List(IrParam))
  TargetMutual(arm_name: String, params: List(IrParam))
}

const wildcard_type_var = "__tco_wildcard"

/// Apply direct self-tail-call optimization and mutual tail-call SCC fusion
/// across all functions in `module`.
pub fn optimize_module(module: IrModule) -> IrModule {
  let candidates =
    list.filter(module.functions, fn(f) {
      option.is_none(f.ffi) && !f.external && f.body != []
    })
  let fn_by_name =
    list.fold(candidates, dict.new(), fn(acc, f) { dict.insert(acc, f.name, f) })
  let candidate_names =
    list.map(candidates, fn(f) { f.name })
    |> set.from_list

  let edges =
    list.fold(candidates, dict.new(), fn(acc, f) {
      let initial_shadowed = param_name_set(f.params)
      let callees =
        collect_tail_callees_stmts(
          f.body,
          fn_by_name,
          candidate_names,
          initial_shadowed,
          set.new(),
        )
      dict.insert(acc, f.name, callees)
    })

  let ordered_nodes = list.map(candidates, fn(f) { f.name })
  let sccs = tarjan_sccs(ordered_nodes, edges)
  let fn_order =
    list.index_fold(module.functions, dict.new(), fn(acc, f, idx) {
      dict.insert(acc, f.name, idx)
    })

  let mutual_sccs =
    list.filter_map(sccs, fn(scc) {
      case list.length(scc) >= 2 {
        False -> Error(Nil)
        True -> {
          let sorted_names =
            list.sort(scc, fn(a, b) {
              let ia = dict.get(fn_order, a) |> result.unwrap(0)
              let ib = dict.get(fn_order, b) |> result.unwrap(0)
              int.compare(ia, ib)
            })
          let scc_fns =
            list.filter_map(sorted_names, fn(name) {
              dict.get(fn_by_name, name)
            })
          case list.length(scc_fns) >= 2 && is_scc_eligible(scc_fns, module) {
            True -> Ok(scc_fns)
            False -> Error(Nil)
          }
        }
      }
    })

  let used_type_names0 = collect_used_type_names(module)
  let used_ctor_names0 = collect_used_ctor_names(module)
  let used_fn_names0 =
    list.fold(module.functions, set.new(), fn(acc, f) {
      set.insert(acc, f.name)
    })

  let #(
    replaced_fns,
    rev_state_types,
    rev_dispatchers,
    _next_idx,
    _used_types,
    _used_ctors,
    _used_fns,
  ) =
    list.fold(
      mutual_sccs,
      #(
        dict.new(),
        [],
        [],
        0,
        used_type_names0,
        used_ctor_names0,
        used_fn_names0,
      ),
      fn(acc, scc_fns) {
        let #(rep_map, types_acc, disp_acc, scc_idx, u_types, u_ctors, u_fns) =
          acc
        let #(wrappers, state_td, dispatcher_fn, u_types1, u_ctors1, u_fns1) =
          fuse_mutual_scc(module, scc_fns, scc_idx, u_types, u_ctors, u_fns)
        let rep_map1 =
          list.fold(wrappers, rep_map, fn(m, wf) { dict.insert(m, wf.name, wf) })
        #(
          rep_map1,
          [state_td, ..types_acc],
          [dispatcher_fn, ..disp_acc],
          scc_idx + 1,
          u_types1,
          u_ctors1,
          u_fns1,
        )
      },
    )

  let updated_functions =
    list.map(module.functions, fn(f) {
      case dict.get(replaced_fns, f.name) {
        Ok(wrapper) -> wrapper
        Error(_) -> optimize_function(f)
      }
    })

  IrModule(
    ..module,
    types: list.append(module.types, list.reverse(rev_state_types)),
    functions: list.append(updated_functions, list.reverse(rev_dispatchers)),
  )
}

/// Detect direct self-tail calls in `func`. If at least one self-tail call is
/// present (and `ffi` is `None`), rewrite the function body into a MoonBit
/// functional `for` state loop (`IrForLoop` with `IrContinue` and `IrBreak`).
pub fn optimize_function(func: IrFunction) -> IrFunction {
  case func.ffi, func.body {
    Some(_), _ | _, [] -> func
    None, _ -> {
      let param_shadows = list.any(func.params, fn(p) { p.name == func.name })
      case param_shadows {
        True -> func
        False -> {
          let normalized_params = normalize_discard_params(func.params)
          let targets =
            dict.from_list([#(func.name, TargetSelf(normalized_params))])
          let initial_shadowed =
            param_name_set(normalized_params)
            |> set.delete(func.name)
          let #(rewritten_body, found_tail_call) =
            rewrite_stmts_tail(func.body, targets, initial_shadowed)
          case found_tail_call {
            False -> func
            True -> {
              let bindings =
                list.map(normalized_params, fn(p) { #(p.name, IrVar(p.name)) })
              let loop_stmt =
                IrStmtExpr(IrForLoop(bindings:, body: rewritten_body))
              IrFunction(..func, params: normalized_params, body: [loop_stmt])
            }
          }
        }
      }
    }
  }
}

fn normalize_discard_params(params: List(IrParam)) -> List(IrParam) {
  list.index_map(params, fn(p, idx) {
    case p.name {
      "_" -> IrParam(..p, name: "__tco_unused_" <> int.to_string(idx))
      _ -> p
    }
  })
}

fn param_name_set(params: List(IrParam)) -> Set(String) {
  list.fold(params, set.new(), fn(acc, p) {
    case p.name {
      "_" -> acc
      n -> set.insert(acc, n)
    }
  })
}

// -----------------------------------------------------------------------------
// Tail-call graph & Tarjan SCC detection
// -----------------------------------------------------------------------------

fn collect_tail_callees_stmts(
  stmts: List(IrStmt),
  fn_by_name: Dict(String, IrFunction),
  candidates: Set(String),
  shadowed: Set(String),
  acc: Set(String),
) -> Set(String) {
  case stmts {
    [] -> acc
    [last] ->
      case last {
        IrStmtExpr(expr) ->
          collect_tail_callees_expr(expr, fn_by_name, candidates, shadowed, acc)
        _ -> acc
      }
    [head, ..tail] -> {
      let next_shadowed = set.union(shadowed, stmt_shadowed_names(head))
      collect_tail_callees_stmts(
        tail,
        fn_by_name,
        candidates,
        next_shadowed,
        acc,
      )
    }
  }
}

fn collect_tail_callees_expr(
  expr: IrExpr,
  fn_by_name: Dict(String, IrFunction),
  candidates: Set(String),
  shadowed: Set(String),
  acc: Set(String),
) -> Set(String) {
  case expr {
    IrCall(function: IrVar(callee), args:) ->
      case set.contains(candidates, callee) && !set.contains(shadowed, callee) {
        False -> acc
        True ->
          case dict.get(fn_by_name, callee) {
            Ok(callee_fn) ->
              case align_args_to_params(args, callee_fn.params) {
                Some(_) -> set.insert(acc, callee)
                None -> acc
              }
            Error(_) -> acc
          }
      }

    IrBlock(stmts) ->
      collect_tail_callees_stmts(stmts, fn_by_name, candidates, shadowed, acc)

    IrMatch(clauses:, ..) ->
      list.fold(clauses, acc, fn(inner_acc, clause) {
        let arm_shadowed = set.union(shadowed, clause_shadowed_names(clause))
        collect_tail_callees_expr(
          clause.body,
          fn_by_name,
          candidates,
          arm_shadowed,
          inner_acc,
        )
      })

    _ -> acc
  }
}

type TarjanState {
  TarjanState(
    next_index: Int,
    indices: Dict(String, Int),
    lowlink: Dict(String, Int),
    on_stack: Set(String),
    stack: List(String),
    sccs: List(List(String)),
  )
}

fn tarjan_sccs(
  nodes: List(String),
  edges: Dict(String, Set(String)),
) -> List(List(String)) {
  let init =
    TarjanState(
      next_index: 0,
      indices: dict.new(),
      lowlink: dict.new(),
      on_stack: set.new(),
      stack: [],
      sccs: [],
    )
  let final_st =
    list.fold(nodes, init, fn(st, node) {
      case dict.has_key(st.indices, node) {
        True -> st
        False -> tarjan_strongconnect(node, edges, st)
      }
    })
  list.reverse(final_st.sccs)
}

fn tarjan_strongconnect(
  v: String,
  edges: Dict(String, Set(String)),
  st: TarjanState,
) -> TarjanState {
  let v_idx = st.next_index
  let st1 =
    TarjanState(
      ..st,
      next_index: v_idx + 1,
      indices: dict.insert(st.indices, v, v_idx),
      lowlink: dict.insert(st.lowlink, v, v_idx),
      on_stack: set.insert(st.on_stack, v),
      stack: [v, ..st.stack],
    )

  let neighbors =
    dict.get(edges, v)
    |> result.unwrap(set.new())
    |> set.to_list

  let st2 =
    list.fold(neighbors, st1, fn(cur_st, w) {
      case dict.get(cur_st.indices, w) {
        Error(_) -> {
          let after_w = tarjan_strongconnect(w, edges, cur_st)
          let low_v = dict.get(after_w.lowlink, v) |> result.unwrap(v_idx)
          let low_w = dict.get(after_w.lowlink, w) |> result.unwrap(v_idx)
          TarjanState(
            ..after_w,
            lowlink: dict.insert(after_w.lowlink, v, int.min(low_v, low_w)),
          )
        }
        Ok(w_idx) ->
          case set.contains(cur_st.on_stack, w) {
            True -> {
              let low_v = dict.get(cur_st.lowlink, v) |> result.unwrap(v_idx)
              TarjanState(
                ..cur_st,
                lowlink: dict.insert(cur_st.lowlink, v, int.min(low_v, w_idx)),
              )
            }
            False -> cur_st
          }
      }
    })

  let low_v = dict.get(st2.lowlink, v) |> result.unwrap(v_idx)
  case low_v == v_idx {
    True -> pop_scc(v, st2, [])
    False -> st2
  }
}

fn pop_scc(
  root: String,
  st: TarjanState,
  rev_scc: List(String),
) -> TarjanState {
  case st.stack {
    [] -> st
    [w, ..rest] -> {
      let next_on_stack = set.delete(st.on_stack, w)
      let next_scc = [w, ..rev_scc]
      let next_st = TarjanState(..st, stack: rest, on_stack: next_on_stack)
      case w == root {
        True -> TarjanState(..next_st, sccs: [next_scc, ..next_st.sccs])
        False -> pop_scc(root, next_st, next_scc)
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Mutual SCC eligibility & polymorphic-recursion check
// -----------------------------------------------------------------------------

fn is_scc_eligible(scc_fns: List(IrFunction), module: IrModule) -> Bool {
  case scc_fns {
    [] | [_] -> False
    [first, ..rest] -> {
      let same_sig_shape =
        list.all(rest, fn(f) {
          f.return_type == first.return_type
          && f.type_params == first.type_params
        })
      case same_sig_shape {
        False -> False
        True ->
          case first.type_params {
            [] -> True
            type_params -> check_scc_no_poly_rec(scc_fns, type_params, module)
          }
      }
    }
  }
}

type SccCheckCtx {
  SccCheckCtx(
    scc_fns: Dict(String, IrFunction),
    scc_type_params: List(String),
    module_fns: Dict(String, IrFunction),
    consts: Dict(String, IrType),
    ctors: Dict(String, #(IrTypeDef, IrVariant)),
    module_name: String,
  )
}

fn check_scc_no_poly_rec(
  scc_fns: List(IrFunction),
  type_params: List(String),
  module: IrModule,
) -> Bool {
  let scc_map =
    list.fold(scc_fns, dict.new(), fn(acc, f) { dict.insert(acc, f.name, f) })
  let module_fns =
    list.fold(module.functions, dict.new(), fn(acc, f) {
      dict.insert(acc, f.name, f)
    })
  let consts =
    list.fold(module.constants, dict.new(), fn(acc, c) {
      dict.insert(acc, c.name, c.value_type)
    })
  let ctors =
    list.fold(module.types, dict.new(), fn(acc, td) {
      list.fold(td.variants, acc, fn(inner, v) {
        dict.insert(inner, v.name, #(td, v))
      })
    })
  let ctx =
    SccCheckCtx(
      scc_fns: scc_map,
      scc_type_params: type_params,
      module_fns:,
      consts:,
      ctors:,
      module_name: module.module_name,
    )

  list.all(scc_fns, fn(f) {
    let env0 =
      list.fold(f.params, dict.new(), fn(acc, p) {
        case p.name {
          "_" -> acc
          n -> dict.insert(acc, n, p.param_type)
        }
      })
    let shadowed0 = param_name_set(f.params)
    check_poly_rec_stmts(f.body, env0, shadowed0, ctx)
  })
}

fn check_poly_rec_stmts(
  stmts: List(IrStmt),
  env: Dict(String, IrType),
  shadowed: Set(String),
  ctx: SccCheckCtx,
) -> Bool {
  case stmts {
    [] -> True
    [last] ->
      case last {
        IrStmtExpr(expr) -> check_poly_rec_expr(expr, env, shadowed, ctx)
        _ -> True
      }
    [head, ..tail] -> {
      let next_env = advance_scc_stmt_env(head, env, ctx)
      let next_shadowed = set.union(shadowed, stmt_shadowed_names(head))
      check_poly_rec_stmts(tail, next_env, next_shadowed, ctx)
    }
  }
}

fn check_poly_rec_expr(
  expr: IrExpr,
  env: Dict(String, IrType),
  shadowed: Set(String),
  ctx: SccCheckCtx,
) -> Bool {
  case expr {
    IrCall(function: IrVar(callee), args:) ->
      case dict.get(ctx.scc_fns, callee), set.contains(shadowed, callee) {
        Ok(callee_fn), False ->
          case align_args_to_params(args, callee_fn.params) {
            None -> True
            Some(#(aligned, _)) ->
              verify_scc_call_types(callee_fn.params, aligned, env, ctx)
          }
        _, _ -> True
      }

    IrBlock(stmts) -> check_poly_rec_stmts(stmts, env, shadowed, ctx)

    IrMatch(subjects:, clauses:) -> {
      let subj_tys =
        list.map(subjects, fn(s) { infer_scc_expr_type(s, env, ctx) })
      list.all(clauses, fn(clause) {
        let arm_env = advance_scc_clause_env(clause, subj_tys, env, ctx)
        let arm_shadowed = set.union(shadowed, clause_shadowed_names(clause))
        check_poly_rec_expr(clause.body, arm_env, arm_shadowed, ctx)
      })
    }

    _ -> True
  }
}

fn verify_scc_call_types(
  callee_params: List(IrParam),
  aligned_args: List(#(Int, IrExpr)),
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Bool {
  let subst_res =
    list.try_fold(
      list.zip(callee_params, aligned_args),
      dict.new(),
      fn(subst, pair) {
        let #(param, #(_idx, arg_expr)) = pair
        let param_vars = ir_util.collect_type_vars_in_type(param.param_type)
        case infer_scc_expr_type(arg_expr, env, ctx) {
          Some(arg_ty) -> unify_scc_types(param.param_type, arg_ty, subst)
          None ->
            case param_vars {
              [] -> Ok(subst)
              _ -> Error(Nil)
            }
        }
      },
    )
  case subst_res {
    Error(_) -> False
    Ok(subst) ->
      list.all(ctx.scc_type_params, fn(tp) {
        case dict.get(subst, tp) {
          Ok(IrTypeVar(bound)) -> bound == tp
          Ok(_) -> False
          Error(_) -> True
        }
      })
  }
}

fn unify_scc_types(
  param_ty: IrType,
  arg_ty: IrType,
  subst: Dict(String, IrType),
) -> Result(Dict(String, IrType), Nil) {
  case param_ty, arg_ty {
    _, IrTypeVar(v) if v == wildcard_type_var -> Ok(subst)
    IrTypeVar(tp), _ ->
      case dict.get(subst, tp) {
        Ok(existing) ->
          case existing == arg_ty {
            True -> Ok(subst)
            False -> Error(Nil)
          }
        Error(_) -> Ok(dict.insert(subst, tp, arg_ty))
      }
    IrTypeList(p_in), IrTypeList(a_in) -> unify_scc_types(p_in, a_in, subst)
    IrTypeResult(p_ok, p_err), IrTypeResult(a_ok, a_err) -> {
      use s1 <- result.try(unify_scc_types(p_ok, a_ok, subst))
      unify_scc_types(p_err, a_err, s1)
    }
    IrTypeTuple(ps), IrTypeTuple(as_) ->
      case list.length(ps) == list.length(as_) {
        False -> Error(Nil)
        True ->
          list.try_fold(list.zip(ps, as_), subst, fn(s, pair) {
            unify_scc_types(pair.0, pair.1, s)
          })
      }
    IrTypeFn(ps, pr), IrTypeFn(as_, ar) ->
      case list.length(ps) == list.length(as_) {
        False -> Error(Nil)
        True -> {
          use s1 <- result.try(
            list.try_fold(list.zip(ps, as_), subst, fn(s, pair) {
              unify_scc_types(pair.0, pair.1, s)
            }),
          )
          unify_scc_types(pr, ar, s1)
        }
      }
    IrTypeNamed(module: pm, name: pn, args: pas, ..),
      IrTypeNamed(module: am, name: an, args: aas, ..)
    ->
      case pm == am && pn == an && list.length(pas) == list.length(aas) {
        False -> Error(Nil)
        True ->
          list.try_fold(list.zip(pas, aas), subst, fn(s, pair) {
            unify_scc_types(pair.0, pair.1, s)
          })
      }
    _, _ ->
      case param_ty == arg_ty {
        True -> Ok(subst)
        False -> Error(Nil)
      }
  }
}

fn advance_scc_stmt_env(
  stmt: IrStmt,
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Dict(String, IrType) {
  case stmt {
    IrStmtLet(pattern:, annotation:, value:) -> {
      let val_ty = case annotation {
        Some(t) -> Some(t)
        None -> infer_scc_expr_type(value, env, ctx)
      }
      case val_ty {
        Some(ty) -> bind_scc_pattern(pattern, ty, ctx, env)
        None -> clear_scc_pattern_vars(pattern, env)
      }
    }
    IrStmtGuard(value:, pattern:, post_bindings:, ..) -> {
      let env1 = case infer_scc_expr_type(value, env, ctx) {
        Some(ty) -> bind_scc_pattern(pattern, ty, ctx, env)
        None -> clear_scc_pattern_vars(pattern, env)
      }
      list.fold(post_bindings, env1, fn(e, b) {
        case infer_scc_expr_type(b.1, e, ctx) {
          Some(ty) -> dict.insert(e, b.0, ty)
          None -> dict.delete(e, b.0)
        }
      })
    }
    IrStmtAssert(_, _) | IrStmtExpr(_) -> env
  }
}

fn advance_scc_clause_env(
  clause: IrClause,
  subj_tys: List(Option(IrType)),
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Dict(String, IrType) {
  let c_env = case clause.patterns {
    [first_alt, ..] ->
      list.fold(list.zip(first_alt, subj_tys), env, fn(e, pair) {
        case pair.1 {
          Some(ty) -> bind_scc_pattern(pair.0, ty, ctx, e)
          None -> clear_scc_pattern_vars(pair.0, e)
        }
      })
    [] -> env
  }
  list.fold(clause.prefix_bindings, c_env, fn(e, b) {
    case infer_scc_expr_type(b.1, e, ctx) {
      Some(ty) -> dict.insert(e, b.0, ty)
      None -> dict.delete(e, b.0)
    }
  })
}

fn clear_scc_pattern_vars(
  pat: IrPattern,
  env: Dict(String, IrType),
) -> Dict(String, IrType) {
  set.fold(ir_util.pattern_bound_vars(pat), env, fn(e, name) {
    dict.delete(e, name)
  })
}

fn bind_scc_pattern(
  pat: IrPattern,
  ty: IrType,
  ctx: SccCheckCtx,
  env: Dict(String, IrType),
) -> Dict(String, IrType) {
  case pat, ty {
    IrPatVar(name), _ -> dict.insert(env, name, ty)
    ir.IrPatStringPrefix(rest: Some(name), ..), _ ->
      dict.insert(env, name, IrTypeString)
    IrPatAs(inner, alias), _ ->
      bind_scc_pattern(inner, ty, ctx, dict.insert(env, alias, ty))
    IrPatTuple(pats), IrTypeTuple(tys) ->
      list.fold(list.zip(pats, tys), env, fn(e, pair) {
        bind_scc_pattern(pair.0, pair.1, ctx, e)
      })
    IrPatVariant(constructor: "Cons", args: [h_arg, t_arg], ..), IrTypeList(in_)
    ->
      env
      |> bind_scc_pattern(h_arg.pattern, in_, ctx, _)
      |> bind_scc_pattern(t_arg.pattern, IrTypeList(in_), ctx, _)
    IrPatVariant(constructor: "Ok", args: [ok_arg], ..), IrTypeResult(ok_t, _)
    -> bind_scc_pattern(ok_arg.pattern, ok_t, ctx, env)
    IrPatVariant(constructor: "Err", args: [err_arg], ..),
      IrTypeResult(_, err_t)
    -> bind_scc_pattern(err_arg.pattern, err_t, ctx, env)
    IrPatVariant(target_module:, constructor:, args:, ..),
      IrTypeNamed(module: ty_mod, name: ty_name, args: ty_args, ..)
    -> {
      let ctor_mod = option.unwrap(target_module, ctx.module_name)
      let resolved_ty_mod = case ty_mod {
        "" -> ctx.module_name
        m -> m
      }
      case dict.get(ctx.ctors, constructor) {
        Ok(#(td, variant))
          if ctor_mod == ctx.module_name
          && resolved_ty_mod == ctx.module_name
          && { td.name == ty_name || td.unmangled_name == ty_name }
        -> {
          let subst =
            list.zip(td.type_params, ty_args)
            |> dict.from_list
          bind_scc_variant_pat_args(args, variant.fields, subst, ctx, env)
        }
        _ -> clear_scc_pattern_vars(pat, env)
      }
    }
    _, _ -> clear_scc_pattern_vars(pat, env)
  }
}

fn bind_scc_variant_pat_args(
  pat_args: List(IrPatArg),
  fields: List(IrVariantField),
  subst: Dict(String, IrType),
  ctx: SccCheckCtx,
  env: Dict(String, IrType),
) -> Dict(String, IrType) {
  let #(labelled, rev_pos) =
    list.fold(pat_args, #(dict.new(), []), fn(acc, arg) {
      let #(lm, pos) = acc
      case arg.label {
        Some(lbl) -> #(dict.insert(lm, lbl, arg.pattern), pos)
        None -> #(lm, [arg.pattern, ..pos])
      }
    })
  let #(next_env, _) =
    list.fold(fields, #(env, list.reverse(rev_pos)), fn(st, fld) {
      let #(e, pos_q) = st
      let fld_ty = apply_scc_type_subst(fld.field_type, subst)
      let matched = case fld.label {
        Some(lbl) ->
          case dict.get(labelled, lbl) {
            Ok(p) -> #(Some(p), pos_q)
            Error(_) -> pop_scc_pat(pos_q)
          }
        None -> pop_scc_pat(pos_q)
      }
      case matched.0 {
        Some(p) -> #(bind_scc_pattern(p, fld_ty, ctx, e), matched.1)
        None -> #(e, matched.1)
      }
    })
  next_env
}

fn pop_scc_pat(
  pos_q: List(IrPattern),
) -> #(Option(IrPattern), List(IrPattern)) {
  case pos_q {
    [p, ..rest] -> #(Some(p), rest)
    [] -> #(None, [])
  }
}

fn infer_scc_expr_type(
  expr: IrExpr,
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Option(IrType) {
  case expr {
    IrInt(_) | IrNegateInt(_) -> Some(IrTypeInt64)
    IrFloat(_) -> Some(IrTypeDouble)
    IrString(_) -> Some(IrTypeString)
    IrBool(_) | IrNegateBool(_) -> Some(IrTypeBool)
    IrUnit -> Some(IrTypeUnit)
    IrBitString(_) -> Some(IrTypeBitArray)
    IrVar(name) ->
      case dict.get(env, name) {
        Ok(ty) -> Some(ty)
        Error(_) ->
          case dict.get(ctx.consts, name) {
            Ok(c_ty) -> Some(c_ty)
            Error(_) ->
              case dict.get(ctx.module_fns, name) {
                Ok(f) ->
                  Some(IrTypeFn(
                    params: list.map(f.params, fn(p) { p.param_type }),
                    return: f.return_type,
                  ))
                Error(_) -> None
              }
          }
      }
    IrTuple(els) -> {
      let inferred = list.map(els, infer_scc_expr_type(_, env, ctx))
      case list.all(inferred, option.is_some) {
        True ->
          Some(IrTypeTuple(list.filter_map(inferred, option.to_result(_, Nil))))
        False -> None
      }
    }
    IrTupleIndex(tuple:, index:) ->
      case infer_scc_expr_type(tuple, env, ctx) {
        Some(IrTypeTuple(els)) -> list_at_idx(els, index)
        _ -> None
      }
    IrList(elements:, tail:) ->
      case tail {
        Some(t) -> infer_scc_expr_type(t, env, ctx)
        None ->
          case elements {
            [first, ..] ->
              option.map(infer_scc_expr_type(first, env, ctx), IrTypeList)
            [] -> Some(IrTypeList(IrTypeVar(wildcard_type_var)))
          }
      }
    IrBinOp(op:, ..) ->
      case op {
        IrEq
        | IrNotEq
        | IrAnd
        | IrOr
        | IrLtInt
        | IrLtEqInt
        | IrGtInt
        | IrGtEqInt
        | IrLtFloat
        | IrLtEqFloat
        | IrGtFloat
        | IrGtEqFloat -> Some(IrTypeBool)
        IrStringConcat -> Some(IrTypeString)
        IrAddInt | IrSubInt | IrMultInt | IrDivInt | IrRemInt ->
          Some(IrTypeInt64)
        IrAddFloat | IrSubFloat | IrMultFloat | IrDivFloat -> Some(IrTypeDouble)
      }
    IrEcho(expr: inner, ..) -> infer_scc_expr_type(inner, env, ctx)
    IrBlock(stmts) -> infer_scc_stmts_tail_type(stmts, env, ctx)
    IrMatch(subjects:, clauses:) -> {
      let subj_tys =
        list.map(subjects, fn(s) { infer_scc_expr_type(s, env, ctx) })
      list.find_map(clauses, fn(c) {
        let c_env = advance_scc_clause_env(c, subj_tys, env, ctx)
        case infer_scc_expr_type(c.body, c_env, ctx) {
          Some(ty) -> Ok(ty)
          None -> Error(Nil)
        }
      })
      |> option.from_result
    }
    IrCall(function:, args:) ->
      case function {
        IrVar(name) ->
          case dict.get(env, name) {
            Ok(IrTypeFn(return: ret, ..)) -> Some(ret)
            Ok(_) -> None
            Error(_) ->
              case dict.get(ctx.module_fns, name) {
                Ok(callee) -> instantiate_scc_fn_ret(callee, args, env, ctx)
                Error(_) -> None
              }
          }
        IrConstructor(target_module: None, name:, ..) ->
          case name, args {
            "Ok", [ok_arg] ->
              option.map(infer_scc_expr_type(ok_arg.value, env, ctx), fn(t) {
                IrTypeResult(t, IrTypeVar(wildcard_type_var))
              })
            "Err", [err_arg] ->
              option.map(infer_scc_expr_type(err_arg.value, env, ctx), fn(t) {
                IrTypeResult(IrTypeVar(wildcard_type_var), t)
              })
            _, _ ->
              case dict.get(ctx.ctors, name) {
                Ok(#(td, variant)) ->
                  instantiate_scc_ctor_ret(td, variant, args, env, ctx)
                Error(_) -> None
              }
          }
        _ -> None
      }
    IrConstructor(target_module: None, name:, ..) ->
      case dict.get(ctx.ctors, name) {
        Ok(#(td, variant)) if variant.fields == [] && td.type_params == [] ->
          Some(
            IrTypeNamed(
              module_alias: None,
              package: "",
              module: ctx.module_name,
              name: td.name,
              args: [],
            ),
          )
        _ -> None
      }
    _ -> None
  }
}

fn infer_scc_stmts_tail_type(
  stmts: List(IrStmt),
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Option(IrType) {
  case stmts {
    [] -> None
    [IrStmtExpr(e)] -> infer_scc_expr_type(e, env, ctx)
    [IrStmtLet(annotation: Some(t), ..)] -> Some(t)
    [IrStmtLet(value:, ..)] | [IrStmtGuard(value:, ..)] ->
      infer_scc_expr_type(value, env, ctx)
    [stmt, ..rest] -> {
      let next_env = advance_scc_stmt_env(stmt, env, ctx)
      infer_scc_stmts_tail_type(rest, next_env, ctx)
    }
  }
}

fn instantiate_scc_fn_ret(
  callee: IrFunction,
  args: List(IrCallArg),
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Option(IrType) {
  case align_args_to_params(args, callee.params) {
    None -> None
    Some(#(aligned, _)) -> {
      let subst_res =
        list.try_fold(
          list.zip(callee.params, aligned),
          dict.new(),
          fn(subst, pair) {
            let #(param, #(_idx, arg_expr)) = pair
            case infer_scc_expr_type(arg_expr, env, ctx) {
              Some(arg_ty) -> unify_scc_types(param.param_type, arg_ty, subst)
              None -> Ok(subst)
            }
          },
        )
      case subst_res {
        Ok(subst) -> Some(apply_scc_type_subst(callee.return_type, subst))
        Error(_) -> None
      }
    }
  }
}

fn instantiate_scc_ctor_ret(
  td: IrTypeDef,
  variant: IrVariant,
  args: List(IrCallArg),
  env: Dict(String, IrType),
  ctx: SccCheckCtx,
) -> Option(IrType) {
  let field_params =
    list.map(variant.fields, fn(f) {
      IrParam(
        label: f.label,
        name: option.unwrap(f.label, "_"),
        param_type: f.field_type,
      )
    })
  case align_args_to_params(args, field_params) {
    None -> None
    Some(#(aligned, _)) -> {
      let subst_res =
        list.try_fold(
          list.zip(field_params, aligned),
          dict.new(),
          fn(subst, pair) {
            let #(param, #(_idx, arg_expr)) = pair
            case infer_scc_expr_type(arg_expr, env, ctx) {
              Some(arg_ty) -> unify_scc_types(param.param_type, arg_ty, subst)
              None -> Ok(subst)
            }
          },
        )
      case subst_res {
        Ok(subst) ->
          Some(IrTypeNamed(
            module_alias: None,
            package: "",
            module: ctx.module_name,
            name: td.name,
            args: list.map(td.type_params, fn(tp) {
              dict.get(subst, tp) |> result.unwrap(IrTypeVar(wildcard_type_var))
            }),
          ))
        Error(_) -> None
      }
    }
  }
}

fn apply_scc_type_subst(ty: IrType, subst: Dict(String, IrType)) -> IrType {
  case ty {
    IrTypeVar(v) -> dict.get(subst, v) |> result.unwrap(ty)
    IrTypeList(inner) -> IrTypeList(apply_scc_type_subst(inner, subst))
    IrTypeResult(ok_t, err_t) ->
      IrTypeResult(
        apply_scc_type_subst(ok_t, subst),
        apply_scc_type_subst(err_t, subst),
      )
    IrTypeTuple(els) ->
      IrTypeTuple(list.map(els, apply_scc_type_subst(_, subst)))
    IrTypeFn(ps, r) ->
      IrTypeFn(
        list.map(ps, apply_scc_type_subst(_, subst)),
        apply_scc_type_subst(r, subst),
      )
    IrTypeNamed(args:, ..) ->
      IrTypeNamed(..ty, args: list.map(args, apply_scc_type_subst(_, subst)))
    _ -> ty
  }
}

fn list_at_idx(items: List(a), index: Int) -> Option(a) {
  case items, index {
    [], _ -> None
    [head, ..], 0 -> Some(head)
    [_, ..tail], i if i > 0 -> list_at_idx(tail, i - 1)
    _, _ -> None
  }
}

// -----------------------------------------------------------------------------
// Mutual SCC fusion into MoonBit functional `for` state machine
// -----------------------------------------------------------------------------

fn fuse_mutual_scc(
  module: IrModule,
  scc_fns: List(IrFunction),
  scc_idx: Int,
  used_types: Set(String),
  used_ctors: Set(String),
  used_fns: Set(String),
) -> #(
  List(IrFunction),
  IrTypeDef,
  IrFunction,
  Set(String),
  Set(String),
  Set(String),
) {
  let state_type_name =
    pick_unique_name("GekkoTcoState" <> int.to_string(scc_idx), used_types)
  let used_types1 = set.insert(used_types, state_type_name)

  let dispatcher_name =
    pick_unique_name("__tco_mutual_" <> int.to_string(scc_idx), used_fns)
  let used_fns1 = set.insert(used_fns, dispatcher_name)

  let #(rev_arm_entries, used_ctors1) =
    list.index_fold(scc_fns, #([], used_ctors), fn(acc, f, member_idx) {
      let #(entries, ctors_acc) = acc
      let base_arm =
        "GekkoTcoArm"
        <> int.to_string(scc_idx)
        <> "_"
        <> int.to_string(member_idx)
      let arm_name = pick_unique_name(base_arm, ctors_acc)
      let norm_params = normalize_discard_params(f.params)
      #(
        [#(f, arm_name, norm_params), ..entries],
        set.insert(ctors_acc, arm_name),
      )
    })
  let arm_entries = list.reverse(rev_arm_entries)

  let targets =
    list.fold(arm_entries, dict.new(), fn(acc, entry) {
      let #(f, arm_name, norm_params) = entry
      dict.insert(acc, f.name, TargetMutual(arm_name:, params: norm_params))
    })

  let scc_type_params = case scc_fns {
    [first, ..] -> first.type_params
    [] -> []
  }
  let scc_return_type = case scc_fns {
    [first, ..] -> first.return_type
    [] -> IrTypeUnit
  }

  let state_variants =
    list.map(arm_entries, fn(entry) {
      let #(_f, arm_name, norm_params) = entry
      let fields =
        list.map(norm_params, fn(p) {
          IrVariantField(
            label: None,
            unmangled_label: None,
            field_type: p.param_type,
          )
        })
      IrVariant(name: arm_name, fields:)
    })

  let state_type_def =
    ir.IrTypeDef(
      name: state_type_name,
      unmangled_name: state_type_name,
      publicity: glance.Private,
      opaque_: False,
      type_params: scc_type_params,
      variants: state_variants,
      external_type: None,
      derive_eq_debug_hash: False,
    )

  let state_ir_type =
    IrTypeNamed(
      module_alias: None,
      package: module.package_name,
      module: module.module_name,
      name: state_type_name,
      args: list.map(scc_type_params, IrTypeVar),
    )

  let used_locals =
    list.fold(arm_entries, set.new(), fn(acc, entry) {
      let #(f, _arm_name, norm_params) = entry
      let p_set = param_name_set(norm_params)
      let fv_set = ir_util.free_vars_stmts(f.body)
      set.union(acc, set.union(p_set, fv_set))
    })
  let state_var = pick_unique_name("__gekko_tco_state", used_locals)

  let clauses =
    list.map(arm_entries, fn(entry) {
      let #(f, arm_name, norm_params) = entry
      let arm_shadowed = param_name_set(norm_params)
      let #(rewritten_body, _found) =
        rewrite_stmts_tail(f.body, targets, arm_shadowed)
      let pat_args = build_arm_pat_args(f.params)
      IrClause(
        patterns: [
          [
            IrPatVariant(
              module_alias: None,
              target_module: None,
              constructor: arm_name,
              args: pat_args,
              with_spread: False,
            ),
          ],
        ],
        guard: None,
        prefix_bindings: [],
        body: IrBlock(rewritten_body),
      )
    })

  let dispatcher_fn =
    IrFunction(
      name: dispatcher_name,
      unmangled_name: dispatcher_name,
      publicity: glance.Private,
      type_params: scc_type_params,
      params: [IrParam(label: None, name: state_var, param_type: state_ir_type)],
      return_type: scc_return_type,
      ffi: None,
      external: False,
      body: [
        IrStmtExpr(
          IrForLoop(bindings: [#(state_var, IrVar(state_var))], body: [
            IrStmtExpr(IrMatch(subjects: [IrVar(state_var)], clauses:)),
          ]),
        ),
      ],
    )

  let wrappers =
    list.map(arm_entries, fn(entry) {
      let #(f, arm_name, norm_params) = entry
      let ctor_args = list.map(norm_params, fn(p) { IrVar(p.name) })
      let init_state_expr = build_arm_ctor_expr(arm_name, ctor_args)
      IrFunction(..f, params: norm_params, body: [
        IrStmtExpr(
          IrCall(function: IrVar(dispatcher_name), args: [
            IrCallArg(label: None, value: init_state_expr),
          ]),
        ),
      ])
    })

  #(
    wrappers,
    state_type_def,
    dispatcher_fn,
    used_types1,
    used_ctors1,
    used_fns1,
  )
}

fn build_arm_pat_args(params: List(IrParam)) -> List(IrPatArg) {
  list.map(params, fn(p) {
    case p.name {
      "_" -> IrPatArg(label: None, pattern: IrPatDiscard)
      name -> IrPatArg(label: None, pattern: IrPatVar(name))
    }
  })
}

fn build_arm_ctor_expr(arm_name: String, arg_exprs: List(IrExpr)) -> IrExpr {
  case arg_exprs {
    [] -> IrConstructor(module_alias: None, target_module: None, name: arm_name)
    _ ->
      IrCall(
        function: IrConstructor(
          module_alias: None,
          target_module: None,
          name: arm_name,
        ),
        args: list.map(arg_exprs, fn(e) { IrCallArg(label: None, value: e) }),
      )
  }
}

fn collect_used_type_names(module: IrModule) -> Set(String) {
  let from_types =
    list.fold(module.types, set.new(), fn(acc, td) {
      acc
      |> set.insert(td.name)
      |> set.insert(td.unmangled_name)
    })
  list.fold(module.type_aliases, from_types, fn(acc, ta) {
    set.insert(acc, ta.name)
  })
}

fn collect_used_ctor_names(module: IrModule) -> Set(String) {
  list.fold(module.types, set.new(), fn(acc, td) {
    list.fold(td.variants, acc, fn(inner, v) { set.insert(inner, v.name) })
  })
}

fn pick_unique_name(base: String, used: Set(String)) -> String {
  case set.contains(used, base) {
    False -> base
    True -> pick_unique_loop(base, 1, used)
  }
}

fn pick_unique_loop(base: String, suffix: Int, used: Set(String)) -> String {
  let cand = base <> "_" <> int.to_string(suffix)
  case set.contains(used, cand) {
    False -> cand
    True -> pick_unique_loop(base, suffix + 1, used)
  }
}

// -----------------------------------------------------------------------------
// Shared tail-position rewriter (self-TCO & mutual SCC TCO)
// -----------------------------------------------------------------------------

fn rewrite_stmts_tail(
  stmts: List(IrStmt),
  targets: Dict(String, TargetSpec),
  shadowed: Set(String),
) -> #(List(IrStmt), Bool) {
  case stmts {
    [] -> #([], False)
    [last] ->
      case last {
        IrStmtExpr(expr) -> {
          let #(rewritten_expr, found) =
            rewrite_expr_tail(expr, targets, shadowed)
          #([IrStmtExpr(rewritten_expr)], found)
        }
        IrStmtLet(IrPatVar(v), _, _) -> #(
          [last, IrStmtExpr(IrBreak(IrVar(v)))],
          False,
        )
        IrStmtLet(IrPatDiscard, None, val) | IrStmtLet(IrPatUnit, None, val) -> #(
          [IrStmtExpr(IrBreak(val))],
          False,
        )
        IrStmtLet(pat, ann, val) -> #(
          [
            IrStmtLet(IrPatVar("__gekko_tco_let"), ann, val),
            IrStmtLet(pat, None, IrVar("__gekko_tco_let")),
            IrStmtExpr(IrBreak(IrVar("__gekko_tco_let"))),
          ],
          False,
        )
        IrStmtGuard(
          value:,
          pattern:,
          guard_condition:,
          abort_message:,
          post_bindings:,
        ) -> #(
          [
            IrStmtLet(IrPatVar("__gekko_tco_guard"), None, value),
            IrStmtGuard(
              IrVar("__gekko_tco_guard"),
              pattern,
              guard_condition,
              abort_message,
              post_bindings,
            ),
            IrStmtExpr(IrBreak(IrVar("__gekko_tco_guard"))),
          ],
          False,
        )
        IrStmtAssert(_, _) -> #([last, IrStmtExpr(IrBreak(IrUnit))], False)
      }
    [head, ..tail] -> {
      let next_shadowed = set.union(shadowed, stmt_shadowed_names(head))
      let #(tail_stmts, found) =
        rewrite_stmts_tail(tail, targets, next_shadowed)
      #([head, ..tail_stmts], found)
    }
  }
}

fn rewrite_expr_tail(
  expr: IrExpr,
  targets: Dict(String, TargetSpec),
  shadowed: Set(String),
) -> #(IrExpr, Bool) {
  case expr {
    IrCall(function: IrVar(callee), args:) ->
      case dict.get(targets, callee), set.contains(shadowed, callee) {
        Ok(spec), False -> {
          let target_params = case spec {
            TargetSelf(params) -> params
            TargetMutual(_, params) -> params
          }
          case align_args_to_params(args, target_params) {
            Some(#(aligned_indexed, order_changed)) -> {
              let wrap_continue = fn(exprs: List(IrExpr)) -> IrExpr {
                case spec {
                  TargetSelf(_) -> IrContinue(exprs)
                  TargetMutual(arm_name:, ..) ->
                    IrContinue([build_arm_ctor_expr(arm_name, exprs)])
                }
              }
              case
                order_changed
                && list.any(args, fn(a) {
                  !ir_util.is_effect_free_expr(a.value)
                })
              {
                True -> {
                  let let_stmts =
                    list.index_map(args, fn(a, src_idx) { #(src_idx, a.value) })
                    |> list.filter_map(fn(pair) {
                      let #(src_idx, val) = pair
                      case ir_util.is_effect_free_expr(val) {
                        True -> Error(Nil)
                        False ->
                          Ok(IrStmtLet(
                            IrPatVar("__tco_arg_" <> int.to_string(src_idx)),
                            None,
                            val,
                          ))
                      }
                    })
                  let bound_exprs =
                    list.map(aligned_indexed, fn(pair) {
                      let #(src_idx, val) = pair
                      case ir_util.is_effect_free_expr(val) {
                        True -> val
                        False -> IrVar("__tco_arg_" <> int.to_string(src_idx))
                      }
                    })
                  #(
                    IrBlock(
                      list.append(let_stmts, [
                        IrStmtExpr(wrap_continue(bound_exprs)),
                      ]),
                    ),
                    True,
                  )
                }
                False -> #(
                  wrap_continue(list.map(aligned_indexed, fn(pair) { pair.1 })),
                  True,
                )
              }
            }
            None -> #(IrBreak(expr), False)
          }
        }
        _, _ -> #(IrBreak(expr), False)
      }

    IrBlock(stmts) -> {
      let #(rewritten_stmts, found) =
        rewrite_stmts_tail(stmts, targets, shadowed)
      #(IrBlock(rewritten_stmts), found)
    }

    IrMatch(subjects:, clauses:) -> {
      let #(rev_clauses, any_found) =
        list.fold(clauses, #([], False), fn(acc, clause) {
          let #(clauses_acc, found_acc) = acc
          let arm_shadowed = set.union(shadowed, clause_shadowed_names(clause))
          let #(rewritten_body, arm_found) =
            rewrite_expr_tail(clause.body, targets, arm_shadowed)
          let new_clause = IrClause(..clause, body: rewritten_body)
          #([new_clause, ..clauses_acc], found_acc || arm_found)
        })
      #(IrMatch(subjects:, clauses: list.reverse(rev_clauses)), any_found)
    }

    IrAbort(_, _) | IrContinue(_) | IrBreak(_) -> #(expr, False)

    _ -> #(IrBreak(expr), False)
  }
}

fn align_args_to_params(
  args: List(IrCallArg),
  params: List(IrParam),
) -> Option(#(List(#(Int, IrExpr)), Bool)) {
  case list.length(args) == list.length(params) {
    False -> None
    True -> {
      let indexed = list.index_map(args, fn(arg, idx) { #(idx, arg) })
      let has_labels = list.any(args, fn(arg) { option.is_some(arg.label) })
      case has_labels {
        False ->
          Some(#(list.map(indexed, fn(pair) { #(pair.0, pair.1.value) }), False))
        True -> {
          let #(labeled_map, rev_positional) =
            list.fold(indexed, #(dict.new(), []), fn(acc, pair) {
              let #(lmap, pos) = acc
              let #(src_idx, arg) = pair
              case arg.label {
                Some(lbl) -> #(
                  dict.insert(lmap, lbl, #(src_idx, arg.value)),
                  pos,
                )
                None -> #(lmap, [#(src_idx, arg.value), ..pos])
              }
            })
          let positional_queue = list.reverse(rev_positional)
          case fill_params(params, labeled_map, positional_queue, []) {
            Some(aligned) -> {
              let order_changed =
                list.index_fold(aligned, False, fn(acc, pair, idx) {
                  acc || pair.0 != idx
                })
              Some(#(aligned, order_changed))
            }
            None -> None
          }
        }
      }
    }
  }
}

fn fill_params(
  params: List(IrParam),
  labeled_map: Dict(String, #(Int, IrExpr)),
  positional: List(#(Int, IrExpr)),
  rev_acc: List(#(Int, IrExpr)),
) -> Option(List(#(Int, IrExpr))) {
  case params {
    [] ->
      case positional {
        [] -> Some(list.reverse(rev_acc))
        _ -> None
      }
    [param, ..rest_params] ->
      case param.label {
        Some(lbl) ->
          case dict.get(labeled_map, lbl) {
            Ok(expr) ->
              fill_params(rest_params, labeled_map, positional, [
                expr,
                ..rev_acc
              ])
            Error(_) ->
              case positional {
                [p_expr, ..rest_pos] ->
                  fill_params(rest_params, labeled_map, rest_pos, [
                    p_expr,
                    ..rev_acc
                  ])
                [] -> None
              }
          }
        None ->
          case positional {
            [p_expr, ..rest_pos] ->
              fill_params(rest_params, labeled_map, rest_pos, [
                p_expr,
                ..rev_acc
              ])
            [] -> None
          }
      }
  }
}

fn stmt_shadowed_names(stmt: IrStmt) -> Set(String) {
  case stmt {
    IrStmtLet(pattern:, ..) -> ir_util.pattern_bound_vars(pattern)
    IrStmtGuard(pattern:, post_bindings:, ..) ->
      list.fold(post_bindings, ir_util.pattern_bound_vars(pattern), fn(acc, b) {
        set.insert(acc, b.0)
      })
    IrStmtAssert(_, _) | IrStmtExpr(_) -> set.new()
  }
}

fn clause_shadowed_names(clause: IrClause) -> Set(String) {
  let pat_names =
    list.fold(clause.patterns, set.new(), fn(acc, alt) {
      list.fold(alt, acc, fn(inner, p) {
        set.union(inner, ir_util.pattern_bound_vars(p))
      })
    })
  list.fold(clause.prefix_bindings, pat_names, fn(acc, b) {
    set.insert(acc, b.0)
  })
}
