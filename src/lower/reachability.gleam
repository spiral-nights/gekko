import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import lower/ir.{
  type IrConstant, type IrFunction, type IrGetter, type IrModule, type IrType,
  type IrTypeAlias, type IrTypeDef, IrConstructor, IrModule, IrModuleRef,
  IrPatVariant, IrTypeNamed, IrVar,
}
import lower/ir_util
import lower/mangle
import project/ffi_config
import project/prepass
import simplifile

/// Whole-project reachability analysis result computed over lowered `IrModule`s.
pub type ReachabilityReport {
  ReachabilityReport(
    reachable_fns: Set(#(String, String)),
    reachable_consts: Set(#(String, String)),
    reachable_types: Set(#(String, String)),
    reachable_modules: Set(String),
    first_caller: Dict(#(String, String), #(String, String)),
    fn_unmangled_names: Dict(#(String, String), String),
    pruned_fn_count: Int,
    pruned_module_count: Int,
  )
}

type WorkItem {
  FnItem(mod_name: String, fn_name: String)
  ConstItem(mod_name: String, const_name: String)
  TypeItem(mod_name: String, type_name: String)
}

type Queue {
  Queue(front: List(WorkItem), back: List(WorkItem))
}

type ModDeclIndex {
  ModDeclIndex(
    ir_mod: IrModule,
    fns: Dict(String, IrFunction),
    consts: Dict(String, IrConstant),
    types: Dict(String, IrTypeDef),
    aliases: Dict(String, IrTypeAlias),
    getters_by_type: Dict(String, List(IrGetter)),
    ctor_to_type: Dict(String, String),
  )
}

type BfsState {
  BfsState(
    queue: Queue,
    reachable_fns: Set(#(String, String)),
    reachable_consts: Set(#(String, String)),
    reachable_types: Set(#(String, String)),
    reachable_modules: Set(String),
    first_caller: Dict(#(String, String), #(String, String)),
  )
}

/// Analyze whole-project reachability starting from all declarations in
/// `root_pkg` modules (and following references into dependency modules and
/// co-located MoonBit `patches/`).
pub fn analyze(
  ir_modules: List(IrModule),
  module_pkg_by_name: Dict(String, String),
  root_pkg: String,
  module_patches: Dict(String, ffi_config.ModulePatch),
  ffi_overrides: Dict(String, prepass.FfiKind),
) -> ReachabilityReport {
  let mod_indices =
    list.fold(ir_modules, dict.new(), fn(acc, m) {
      dict.insert(acc, m.module_name, build_mod_decl_index(m))
    })

  let gleam_patch_map = build_gleam_patch_map(ffi_overrides)

  let fn_unmangled_names =
    list.fold(ir_modules, dict.new(), fn(acc, m) {
      list.fold(m.functions, acc, fn(inner, f) {
        dict.insert(inner, #(m.module_name, f.name), f.unmangled_name)
      })
    })

  let init_state =
    BfsState(
      queue: Queue(front: [], back: []),
      reachable_fns: set.new(),
      reachable_consts: set.new(),
      reachable_types: set.new(),
      reachable_modules: set.new(),
      first_caller: dict.new(),
    )

  let seeded_state =
    list.fold(ir_modules, init_state, fn(st, m) {
      let pkg =
        dict.get(module_pkg_by_name, m.module_name) |> result.unwrap(root_pkg)
      case pkg == root_pkg {
        False -> st
        True -> {
          let st =
            list.fold(m.functions, st, fn(s, f) {
              enqueue_fn(s, m.module_name, f.name, None, mod_indices)
            })
          let st =
            list.fold(m.constants, st, fn(s, c) {
              enqueue_const(s, m.module_name, c.name, mod_indices)
            })
          let st =
            list.fold(m.types, st, fn(s, td) {
              enqueue_type(s, m.module_name, td.name, mod_indices)
            })
          list.fold(m.type_aliases, st, fn(s, ta) {
            enqueue_type(s, m.module_name, ta.name, mod_indices)
          })
        }
      }
    })

  let final_state =
    run_bfs(
      seeded_state,
      mod_indices,
      module_pkg_by_name,
      root_pkg,
      module_patches,
      gleam_patch_map,
    )

  let #(pruned_fn_count, pruned_module_count) =
    list.fold(ir_modules, #(0, 0), fn(acc, m) {
      let #(fn_acc, mod_acc) = acc
      let pkg =
        dict.get(module_pkg_by_name, m.module_name) |> result.unwrap(root_pkg)
      case pkg == root_pkg {
        True -> acc
        False -> {
          let unreached_fns =
            list.count(m.functions, fn(f) {
              !set.contains(final_state.reachable_fns, #(m.module_name, f.name))
            })
          let keeps_any = module_has_kept_decls(m, final_state)
          let next_mod_acc = case keeps_any {
            True -> mod_acc
            False -> mod_acc + 1
          }
          #(fn_acc + unreached_fns, next_mod_acc)
        }
      }
    })

  ReachabilityReport(
    reachable_fns: final_state.reachable_fns,
    reachable_consts: final_state.reachable_consts,
    reachable_types: final_state.reachable_types,
    reachable_modules: final_state.reachable_modules,
    first_caller: final_state.first_caller,
    fn_unmangled_names:,
    pruned_fn_count:,
    pruned_module_count:,
  )
}

/// Remove unreachable dependency functions, constants, types, type aliases,
/// getters, and completely unused dependency modules from `ir_modules`.
/// Root-package modules are always preserved untouched.
pub fn prune_modules(
  ir_modules: List(IrModule),
  module_pkg_by_name: Dict(String, String),
  root_pkg: String,
  report: ReachabilityReport,
) -> List(IrModule) {
  list.filter_map(ir_modules, fn(m) {
    let pkg =
      dict.get(module_pkg_by_name, m.module_name) |> result.unwrap(root_pkg)
    case pkg == root_pkg {
      True -> Ok(m)
      False -> {
        let kept_fns =
          list.filter(m.functions, fn(f) {
            set.contains(report.reachable_fns, #(m.module_name, f.name))
          })
        let kept_consts =
          list.filter(m.constants, fn(c) {
            set.contains(report.reachable_consts, #(m.module_name, c.name))
          })
        let kept_types =
          list.filter(m.types, fn(td) {
            set.contains(report.reachable_types, #(m.module_name, td.name))
          })
        let kept_aliases =
          list.filter(m.type_aliases, fn(ta) {
            set.contains(report.reachable_types, #(m.module_name, ta.name))
          })
        let kept_getters =
          list.filter(m.getters, fn(g) {
            set.contains(report.reachable_types, #(m.module_name, g.type_name))
          })
        case kept_fns, kept_consts, kept_types, kept_aliases {
          [], [], [], [] -> Error(Nil)
          _, _, _, _ ->
            Ok(
              IrModule(
                ..m,
                types: kept_types,
                type_aliases: kept_aliases,
                getters: kept_getters,
                constants: kept_consts,
                functions: kept_fns,
              ),
            )
        }
      }
    }
  })
}

/// Return the shortest `#(module, unmangled_fn_name)` call chain from a root
/// declaration to `#(mod_name, fn_name)`, or `[]` if unreachable.
pub fn call_chain(
  report: ReachabilityReport,
  mod_name: String,
  fn_name: String,
) -> List(#(String, String)) {
  let canon_key = resolve_report_fn_key(report, mod_name, fn_name)
  case set.contains(report.reachable_fns, canon_key) {
    False -> []
    True -> walk_call_chain(canon_key, report, set.new(), [])
  }
}

fn resolve_report_fn_key(
  report: ReachabilityReport,
  mod_name: String,
  fn_name: String,
) -> #(String, String) {
  let direct = #(mod_name, fn_name)
  case dict.has_key(report.fn_unmangled_names, direct) {
    True -> direct
    False -> #(mod_name, mangle.mangle_ident(fn_name))
  }
}

fn walk_call_chain(
  cur: #(String, String),
  report: ReachabilityReport,
  visited: Set(#(String, String)),
  acc: List(#(String, String)),
) -> List(#(String, String)) {
  case set.contains(visited, cur) {
    True -> acc
    False -> {
      let unmangled =
        dict.get(report.fn_unmangled_names, cur) |> result.unwrap(cur.1)
      let next_acc = [#(cur.0, unmangled), ..acc]
      case dict.get(report.first_caller, cur) {
        Error(_) -> next_acc
        Ok(parent) ->
          walk_call_chain(parent, report, set.insert(visited, cur), next_acc)
      }
    }
  }
}

fn module_has_kept_decls(m: IrModule, st: BfsState) -> Bool {
  list.any(m.functions, fn(f) {
    set.contains(st.reachable_fns, #(m.module_name, f.name))
  })
  || list.any(m.constants, fn(c) {
    set.contains(st.reachable_consts, #(m.module_name, c.name))
  })
  || list.any(m.types, fn(td) {
    set.contains(st.reachable_types, #(m.module_name, td.name))
  })
  || list.any(m.type_aliases, fn(ta) {
    set.contains(st.reachable_types, #(m.module_name, ta.name))
  })
}

fn build_mod_decl_index(m: IrModule) -> ModDeclIndex {
  let fns =
    list.fold(m.functions, dict.new(), fn(acc, f) {
      acc
      |> dict.insert(f.name, f)
      |> dict.insert(f.unmangled_name, f)
    })
  let consts =
    list.fold(m.constants, dict.new(), fn(acc, c) {
      acc
      |> dict.insert(c.name, c)
      |> dict.insert(c.unmangled_name, c)
    })
  let types =
    list.fold(m.types, dict.new(), fn(acc, td) {
      acc
      |> dict.insert(td.name, td)
      |> dict.insert(td.unmangled_name, td)
    })
  let aliases =
    list.fold(m.type_aliases, dict.new(), fn(acc, ta) {
      dict.insert(acc, ta.name, ta)
    })
  let getters_by_type =
    list.fold(m.getters, dict.new(), fn(acc, g) {
      let existing = dict.get(acc, g.type_name) |> result.unwrap([])
      dict.insert(acc, g.type_name, [g, ..existing])
    })
  let ctor_to_type =
    list.fold(m.types, dict.new(), fn(acc, td) {
      list.fold(td.variants, acc, fn(inner, v) {
        dict.insert(inner, v.name, td.name)
      })
    })
  ModDeclIndex(
    ir_mod: m,
    fns:,
    consts:,
    types:,
    aliases:,
    getters_by_type:,
    ctor_to_type:,
  )
}

fn q_push(q: Queue, item: WorkItem) -> Queue {
  Queue(front: q.front, back: [item, ..q.back])
}

fn q_pop(q: Queue) -> Option(#(WorkItem, Queue)) {
  case q.front {
    [head, ..rest] -> Some(#(head, Queue(front: rest, back: q.back)))
    [] ->
      case list.reverse(q.back) {
        [] -> None
        [head, ..rest] -> Some(#(head, Queue(front: rest, back: [])))
      }
  }
}

fn enqueue_fn(
  st: BfsState,
  mod_name: String,
  raw_fn_name: String,
  caller: Option(#(String, String)),
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) ->
      case dict.get(idx.fns, raw_fn_name) {
        Error(_) -> st
        Ok(f) -> {
          let key = #(mod_name, f.name)
          case set.contains(st.reachable_fns, key) {
            True -> st
            False -> {
              let next_caller = case caller {
                Some(c) if c != key -> dict.insert(st.first_caller, key, c)
                _ -> st.first_caller
              }
              BfsState(
                ..st,
                queue: q_push(st.queue, FnItem(mod_name, f.name)),
                reachable_fns: set.insert(st.reachable_fns, key),
                first_caller: next_caller,
              )
            }
          }
        }
      }
  }
}

fn enqueue_const(
  st: BfsState,
  mod_name: String,
  raw_const_name: String,
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) ->
      case dict.get(idx.consts, raw_const_name) {
        Error(_) -> st
        Ok(c) -> {
          let key = #(mod_name, c.name)
          case set.contains(st.reachable_consts, key) {
            True -> st
            False ->
              BfsState(
                ..st,
                queue: q_push(st.queue, ConstItem(mod_name, c.name)),
                reachable_consts: set.insert(st.reachable_consts, key),
              )
          }
        }
      }
  }
}

fn enqueue_type(
  st: BfsState,
  mod_name: String,
  raw_type_name: String,
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) -> {
      let resolved = case dict.get(idx.types, raw_type_name) {
        Ok(td) -> Some(td.name)
        Error(_) ->
          case dict.get(idx.aliases, raw_type_name) {
            Ok(ta) -> Some(ta.name)
            Error(_) -> None
          }
      }
      case resolved {
        None -> st
        Some(canon_name) -> {
          let key = #(mod_name, canon_name)
          case set.contains(st.reachable_types, key) {
            True -> st
            False ->
              BfsState(
                ..st,
                queue: q_push(st.queue, TypeItem(mod_name, canon_name)),
                reachable_types: set.insert(st.reachable_types, key),
              )
          }
        }
      }
    }
  }
}

fn enqueue_symbol_in_mod(
  st: BfsState,
  target_mod: String,
  symbol: String,
  caller: Option(#(String, String)),
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, target_mod) {
    Error(_) -> st
    Ok(idx) ->
      case dict.has_key(idx.fns, symbol) {
        True -> enqueue_fn(st, target_mod, symbol, caller, mod_indices)
        False ->
          case dict.has_key(idx.consts, symbol) {
            True -> enqueue_const(st, target_mod, symbol, mod_indices)
            False ->
              case dict.get(idx.ctor_to_type, symbol) {
                Ok(ty_name) ->
                  enqueue_type(st, target_mod, ty_name, mod_indices)
                Error(_) -> enqueue_type(st, target_mod, symbol, mod_indices)
              }
          }
      }
  }
}

fn run_bfs(
  st: BfsState,
  mod_indices: Dict(String, ModDeclIndex),
  module_pkg_by_name: Dict(String, String),
  root_pkg: String,
  module_patches: Dict(String, ffi_config.ModulePatch),
  gleam_patch_map: Dict(#(String, String), #(String, String)),
) -> BfsState {
  case q_pop(st.queue) {
    None -> st
    Some(#(item, next_q)) -> {
      let st = BfsState(..st, queue: next_q)
      let st = case item {
        FnItem(mod_name, fn_name) -> {
          let st =
            mark_module_reached(
              st,
              mod_name,
              mod_indices,
              module_pkg_by_name,
              root_pkg,
              module_patches,
            )
          visit_fn(
            st,
            mod_name,
            fn_name,
            mod_indices,
            module_pkg_by_name,
            gleam_patch_map,
          )
        }
        ConstItem(mod_name, const_name) -> {
          let st =
            mark_module_reached(
              st,
              mod_name,
              mod_indices,
              module_pkg_by_name,
              root_pkg,
              module_patches,
            )
          visit_const(st, mod_name, const_name, mod_indices)
        }
        TypeItem(mod_name, type_name) -> {
          let st =
            mark_module_reached(
              st,
              mod_name,
              mod_indices,
              module_pkg_by_name,
              root_pkg,
              module_patches,
            )
          visit_type(st, mod_name, type_name, mod_indices)
        }
      }
      run_bfs(
        st,
        mod_indices,
        module_pkg_by_name,
        root_pkg,
        module_patches,
        gleam_patch_map,
      )
    }
  }
}

fn visit_fn(
  st: BfsState,
  mod_name: String,
  fn_name: String,
  mod_indices: Dict(String, ModDeclIndex),
  module_pkg_by_name: Dict(String, String),
  gleam_patch_map: Dict(#(String, String), #(String, String)),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) ->
      case dict.get(idx.fns, fn_name) {
        Error(_) -> st
        Ok(f) -> {
          let caller = Some(#(mod_name, f.name))
          let st = case f.ffi {
            Some(prepass.GleamPatch(source_module:, source_function:)) ->
              enqueue_fn(
                st,
                source_module,
                source_function,
                caller,
                mod_indices,
              )
            _ -> st
          }
          let mod_pkg =
            dict.get(module_pkg_by_name, mod_name) |> result.unwrap("")
          let st = case
            lookup_gleam_patch_source(
              gleam_patch_map,
              mod_pkg,
              mod_name,
              f.unmangled_name,
            )
          {
            Some(#(src_mod, src_fn)) ->
              enqueue_fn(st, src_mod, src_fn, caller, mod_indices)
            None -> st
          }
          let st =
            list.fold(f.params, st, fn(s, p) {
              visit_ir_type(p.param_type, mod_name, s, mod_indices)
            })
          let st = visit_ir_type(f.return_type, mod_name, st, mod_indices)
          let visitor = make_ref_visitor(mod_name, caller, mod_indices)
          ir_util.fold_stmts(f.body, st, visitor)
        }
      }
  }
}

fn visit_const(
  st: BfsState,
  mod_name: String,
  const_name: String,
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) ->
      case dict.get(idx.consts, const_name) {
        Error(_) -> st
        Ok(c) -> {
          let st = visit_ir_type(c.value_type, mod_name, st, mod_indices)
          let visitor = make_ref_visitor(mod_name, None, mod_indices)
          ir_util.fold_expr(c.value, st, visitor)
        }
      }
  }
}

fn visit_type(
  st: BfsState,
  mod_name: String,
  type_name: String,
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case dict.get(mod_indices, mod_name) {
    Error(_) -> st
    Ok(idx) -> {
      let st = case dict.get(idx.types, type_name) {
        Error(_) -> st
        Ok(td) ->
          list.fold(td.variants, st, fn(s, v) {
            list.fold(v.fields, s, fn(f_acc, f) {
              visit_ir_type(f.field_type, mod_name, f_acc, mod_indices)
            })
          })
      }
      let st = case dict.get(idx.aliases, type_name) {
        Error(_) -> st
        Ok(ta) -> visit_ir_type(ta.aliased, mod_name, st, mod_indices)
      }
      let getters =
        dict.get(idx.getters_by_type, type_name) |> result.unwrap([])
      list.fold(getters, st, fn(s, g) {
        visit_ir_type(g.return_type, mod_name, s, mod_indices)
      })
    }
  }
}

fn visit_ir_type(
  ty: IrType,
  cur_mod: String,
  st: BfsState,
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  ir_util.fold_type(ty, st, fn(s, t) {
    case t {
      IrTypeNamed(module:, name:, ..) -> {
        let target_mod = case module {
          "" -> cur_mod
          other -> other
        }
        enqueue_type(s, target_mod, name, mod_indices)
      }
      _ -> s
    }
  })
}

fn make_ref_visitor(
  cur_mod: String,
  caller: Option(#(String, String)),
  mod_indices: Dict(String, ModDeclIndex),
) -> ir_util.IrVisitor(BfsState, Nil) {
  ir_util.IrVisitor(
    ..ir_util.default_visitor(),
    on_type: fn(s, t) {
      case t {
        IrTypeNamed(module:, name:, ..) -> {
          let target_mod = case module {
            "" -> cur_mod
            other -> other
          }
          Ok(enqueue_type(s, target_mod, name, mod_indices))
        }
        _ -> Ok(s)
      }
    },
    on_expr: fn(s, e) {
      case e {
        IrVar(name) ->
          Ok(enqueue_symbol_in_mod(s, cur_mod, name, caller, mod_indices))
        IrModuleRef(target_module:, symbol:, ..) ->
          Ok(enqueue_symbol_in_mod(
            s,
            target_module,
            symbol,
            caller,
            mod_indices,
          ))
        IrConstructor(target_module:, name:, ..) -> {
          let tm = option.unwrap(target_module, cur_mod)
          case dict.get(mod_indices, tm) {
            Error(_) -> Ok(s)
            Ok(idx) ->
              case dict.get(idx.ctor_to_type, name) {
                Ok(ty_name) -> Ok(enqueue_type(s, tm, ty_name, mod_indices))
                Error(_) -> Ok(s)
              }
          }
        }
        _ -> Ok(s)
      }
    },
    on_pattern: fn(s, p) {
      case p {
        IrPatVariant(target_module:, constructor:, ..) -> {
          let tm = option.unwrap(target_module, cur_mod)
          case dict.get(mod_indices, tm) {
            Error(_) -> Ok(s)
            Ok(idx) ->
              case dict.get(idx.ctor_to_type, constructor) {
                Ok(ty_name) -> Ok(enqueue_type(s, tm, ty_name, mod_indices))
                Error(_) -> Ok(s)
              }
          }
        }
        _ -> Ok(s)
      }
    },
  )
}

fn mark_module_reached(
  st: BfsState,
  mod_name: String,
  mod_indices: Dict(String, ModDeclIndex),
  module_pkg_by_name: Dict(String, String),
  root_pkg: String,
  module_patches: Dict(String, ffi_config.ModulePatch),
) -> BfsState {
  case set.contains(st.reachable_modules, mod_name) {
    True -> st
    False -> {
      let st =
        BfsState(
          ..st,
          reachable_modules: set.insert(st.reachable_modules, mod_name),
        )
      let mod_pkg =
        dict.get(module_pkg_by_name, mod_name) |> result.unwrap(root_pkg)
      let patches =
        lookup_module_patches_local(mod_pkg, mod_name, module_patches)
        |> list.filter(fn(p) { !is_builtin_alias_only_patch(p) })
      case patches {
        [] -> st
        _ -> enqueue_patch_deps(st, mod_name, patches, mod_indices)
      }
    }
  }
}

fn lookup_module_patches_local(
  pkg_name: String,
  mod_name: String,
  module_patches: Dict(String, ffi_config.ModulePatch),
) -> List(ffi_config.ModulePatch) {
  [pkg_name <> ":" <> mod_name, pkg_name <> "." <> mod_name, mod_name]
  |> list.filter_map(fn(k) { dict.get(module_patches, k) })
}

fn is_builtin_alias_only_patch(patch: ffi_config.ModulePatch) -> Bool {
  patch.types == []
  && patch.functions == []
  && patch.imports == []
  && patch.type_aliases != []
  && list.all(patch.type_aliases, fn(ta) {
    let #(ty_name, ext_ty) = ta
    ext_ty.package == "builtin" && ext_ty.type_name == ty_name
  })
}

fn enqueue_patch_deps(
  st: BfsState,
  mod_name: String,
  patches: List(ffi_config.ModulePatch),
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  let alias_to_mod = build_patch_alias_map(mod_name, patches, mod_indices)
  list.fold(patches, st, fn(s, patch) {
    let s =
      list.fold(patch.functions, s, fn(inner, fn_name) {
        enqueue_fn(inner, mod_name, fn_name, None, mod_indices)
      })
    let s =
      list.fold(patch.types, s, fn(inner, ty_name) {
        enqueue_type(inner, mod_name, ty_name, mod_indices)
      })
    let s =
      list.fold(patch.type_aliases, s, fn(inner, ta) {
        enqueue_type(inner, mod_name, ta.0, mod_indices)
      })
    list.fold(patch.files, s, fn(inner, f) {
      case simplifile.read(from: f.source_path) {
        Error(_) -> inner
        Ok(src) ->
          enqueue_mbt_source_refs(
            inner,
            mod_name,
            src,
            alias_to_mod,
            mod_indices,
          )
      }
    })
  })
}

fn build_patch_alias_map(
  mod_name: String,
  patches: List(ffi_config.ModulePatch),
  mod_indices: Dict(String, ModDeclIndex),
) -> Dict(String, String) {
  let from_gleam = case dict.get(mod_indices, mod_name) {
    Error(_) -> dict.new()
    Ok(idx) ->
      list.fold(idx.ir_mod.imports, dict.new(), fn(acc, imp) {
        let alias = option.unwrap(imp.alias, default_import_alias(imp.module))
        dict.insert(acc, alias, imp.module)
      })
  }
  list.fold(patches, from_gleam, fn(acc, patch) {
    list.fold(patch.imports, acc, fn(inner, imp) {
      case dict.has_key(mod_indices, imp.package) {
        False -> inner
        True -> {
          let alias =
            option.unwrap(imp.alias, default_import_alias(imp.package))
          dict.insert(inner, alias, imp.package)
        }
      }
    })
  })
}

fn default_import_alias(raw_package: String) -> String {
  let segment =
    raw_package
    |> string.split("/")
    |> list.filter(fn(s) { s != "" })
    |> list.last
    |> result.unwrap(raw_package)
  mangle.mangle_ident(segment)
}

fn enqueue_mbt_source_refs(
  st: BfsState,
  cur_mod: String,
  src: String,
  alias_to_mod: Dict(String, String),
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  scan_mbt_tokens(
    string.to_utf_codepoints(src),
    st,
    cur_mod,
    alias_to_mod,
    mod_indices,
  )
}

fn scan_mbt_tokens(
  cps: List(UtfCodepoint),
  st: BfsState,
  cur_mod: String,
  alias_to_mod: Dict(String, String),
  mod_indices: Dict(String, ModDeclIndex),
) -> BfsState {
  case cps {
    [] -> st
    [cp, ..rest] -> {
      let n = string.utf_codepoint_to_int(cp)
      case n == 64 {
        // '@' -> check @alias.ident
        True -> {
          let #(alias_str, after_alias) = take_ident(rest, [])
          case alias_str != "", after_alias {
            True, [dot_cp, ..after_dot] ->
              case string.utf_codepoint_to_int(dot_cp) == 46 {
                True -> {
                  let #(sym_str, rem) = take_ident(after_dot, [])
                  let next_st = case
                    sym_str != "",
                    dict.get(alias_to_mod, alias_str)
                  {
                    True, Ok(target_mod) ->
                      enqueue_symbol_in_mod(
                        st,
                        target_mod,
                        sym_str,
                        None,
                        mod_indices,
                      )
                    _, _ -> st
                  }
                  scan_mbt_tokens(
                    rem,
                    next_st,
                    cur_mod,
                    alias_to_mod,
                    mod_indices,
                  )
                }
                False ->
                  scan_mbt_tokens(
                    after_alias,
                    st,
                    cur_mod,
                    alias_to_mod,
                    mod_indices,
                  )
              }
            _, _ ->
              scan_mbt_tokens(
                after_alias,
                st,
                cur_mod,
                alias_to_mod,
                mod_indices,
              )
          }
        }
        False ->
          case is_ident_start(n) {
            True -> {
              let #(ident_str, rem) = take_ident(rest, [cp])
              let next_st =
                enqueue_symbol_in_mod(st, cur_mod, ident_str, None, mod_indices)
              scan_mbt_tokens(rem, next_st, cur_mod, alias_to_mod, mod_indices)
            }
            False ->
              scan_mbt_tokens(rest, st, cur_mod, alias_to_mod, mod_indices)
          }
      }
    }
  }
}

fn take_ident(
  cps: List(UtfCodepoint),
  rev_acc: List(UtfCodepoint),
) -> #(String, List(UtfCodepoint)) {
  case rev_acc {
    [] ->
      case cps {
        [first, ..rest] ->
          case is_ident_start(string.utf_codepoint_to_int(first)) {
            True -> take_ident_cont(rest, [first])
            False -> #("", cps)
          }
        [] -> #("", [])
      }
    _ -> take_ident_cont(cps, rev_acc)
  }
}

fn take_ident_cont(
  cps: List(UtfCodepoint),
  rev_acc: List(UtfCodepoint),
) -> #(String, List(UtfCodepoint)) {
  case cps {
    [cp, ..rest] ->
      case is_ident_cont(string.utf_codepoint_to_int(cp)) {
        True -> take_ident_cont(rest, [cp, ..rev_acc])
        False -> #(string.from_utf_codepoints(list.reverse(rev_acc)), cps)
      }
    [] -> #(string.from_utf_codepoints(list.reverse(rev_acc)), [])
  }
}

fn is_ident_start(n: Int) -> Bool {
  { n >= 65 && n <= 90 } || { n >= 97 && n <= 122 } || n == 95
}

fn is_ident_cont(n: Int) -> Bool {
  is_ident_start(n) || { n >= 48 && n <= 57 }
}

fn build_gleam_patch_map(
  ffi_overrides: Dict(String, prepass.FfiKind),
) -> Dict(#(String, String), #(String, String)) {
  dict.fold(ffi_overrides, dict.new(), fn(acc, key, kind) {
    case kind {
      prepass.GleamPatch(source_module:, source_function:) ->
        case split_last_dot_local(key) {
          Error(_) -> acc
          Ok(#(mod_key, fn_name)) ->
            dict.insert(acc, #(mod_key, fn_name), #(
              source_module,
              source_function,
            ))
        }
      _ -> acc
    }
  })
}

fn lookup_gleam_patch_source(
  gleam_patch_map: Dict(#(String, String), #(String, String)),
  pkg_name: String,
  mod_name: String,
  fn_name: String,
) -> Option(#(String, String)) {
  let keys = case pkg_name {
    "" -> [mod_name]
    _ -> [
      pkg_name <> ":" <> mod_name,
      pkg_name <> "." <> mod_name,
      mod_name,
    ]
  }
  list.find_map(keys, fn(k) { dict.get(gleam_patch_map, #(k, fn_name)) })
  |> option.from_result
}

fn split_last_dot_local(s: String) -> Result(#(String, String), Nil) {
  case string.split(s, ".") {
    [] | [_] -> Error(Nil)
    parts ->
      case list.reverse(parts) {
        [last, ..rest_rev] ->
          Ok(#(string.join(list.reverse(rest_rev), "."), last))
        [] -> Error(Nil)
      }
  }
}
