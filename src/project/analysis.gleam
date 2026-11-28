import emit/pkg_config
import filepath
import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import index/symbol_table.{type SymbolTable}
import lower/desugar
import lower/ir.{type IrModule}
import lower/tco
import moonbit/ffi_meta.{type FfiMetadata}
import project/ffi_config
import project/interface.{type PackageInterface, PackageInterface}
import project/loader.{type DiscoveredPkg, type LoadedDependency}
import project/prepass.{type PrepassResult}
import project/staging
import simplifile

/// Complete lowered project analysis shared between compilation (`workspace`)
/// and companion shim tooling (`shim_cli`).
pub type ProjectAnalysis {
  ProjectAnalysis(
    project_name: String,
    version: String,
    packages_hash: String,
    discovered_deps: List(DiscoveredPkg),
    loaded_deps: List(LoadedDependency),
    discovered_versions: Dict(String, String),
    overlays: ffi_config.MergedOverlays,
    root_overlay: ffi_config.PackageOverlay,
    all_modules: List(#(String, String, glance.Module, PrepassResult)),
    non_mirror_modules: List(#(String, String, glance.Module, PrepassResult)),
    module_pkg_by_name: Dict(String, String),
    all_discovered_mod_keys: Set(String),
    pruned_module_count: Int,
    ffi_metadata: FfiMetadata,
    table: SymbolTable,
    resolved_pkg_dirs: Dict(String, String),
    ir_modules: List(IrModule),
  )
}

/// Load a project's context and run full project analysis (dependencies,
/// staged `package-interface`, parsing, FFI metadata, symbol table, lowering, TCO).
pub fn load_project_analysis(
  project_root: String,
  include_tests: Bool,
  validate_externals: Bool,
  scan_module_patches: Bool,
) -> Result(ProjectAnalysis, String) {
  use ctx <- result.try(loader.load_project_context(project_root, include_tests))
  analyze_project_context(
    project_root,
    ctx,
    include_tests,
    validate_externals,
    scan_module_patches,
  )
}

/// Run project analysis on an already-loaded `ProjectContext` without module pruning.
pub fn analyze_project_context(
  project_root: String,
  ctx: loader.ProjectContext,
  include_tests: Bool,
  validate_externals: Bool,
  scan_module_patches: Bool,
) -> Result(ProjectAnalysis, String) {
  analyze_project_context_with_pruning(
    project_root,
    ctx,
    include_tests,
    validate_externals,
    scan_module_patches,
    False,
  )
}

/// Run project analysis on an already-loaded `ProjectContext`, optionally pruning
/// dependency modules unreachable from root `src/` (and `test/`) imports.
pub fn analyze_project_context_with_pruning(
  project_root: String,
  ctx: loader.ProjectContext,
  include_tests: Bool,
  validate_externals: Bool,
  scan_module_patches: Bool,
  prune_unused: Bool,
) -> Result(ProjectAnalysis, String) {
  let project_name = ctx.project_name
  let version = ctx.version
  let packages_hash = ctx.packages_hash
  let discovered_deps = ctx.dependencies
  let overlays = ctx.overlays
  let discovered_versions =
    list.fold(
      discovered_deps,
      dict.from_list([#(project_name, version)]),
      fn(acc, dep) { dict.insert(acc, dep.package_name, dep.version) },
    )

  let src_dir = filepath.join(project_root, "src")
  use src_modules <- result.try(case simplifile.is_directory(src_dir) {
    Ok(True) -> loader.discover_and_parse(src_dir, None)
    _ ->
      case validate_externals {
        True -> loader.discover_and_parse(src_dir, None)
        False -> Ok([])
      }
  })

  let test_dir = filepath.join(project_root, "test")
  use test_modules <- result.try(
    case include_tests, simplifile.is_directory(test_dir) {
      True, Ok(True) -> {
        use parsed <- result.try(loader.discover_and_parse(
          test_dir,
          Some("test"),
        ))
        Ok(list.map(parsed, strip_gleeunit_harness))
      }
      _, _ -> Ok([])
    },
  )

  use #(all_discovered_mod_keys, dep_mod_files, total_dep_mod_count) <- result.try(
    index_discovered_dep_modules(
      project_name,
      discovered_deps,
      src_modules,
      test_modules,
    ),
  )

  let effective_prune = prune_unused && ctx.root_overlay.shim == None
  use #(loaded_deps, pruned_module_count) <- result.try(case effective_prune {
    False -> {
      use deps <- result.try(
        loader.load_discovered_dependencies_with_validation(
          project_root,
          discovered_deps,
          overlays.overrides,
          overlays.target_branches,
          Some(packages_hash),
          validate_externals,
        ),
      )
      Ok(#(deps, 0))
    }
    True ->
      load_reachable_dependencies(
        project_root,
        discovered_deps,
        dep_mod_files,
        total_dep_mod_count,
        src_modules,
        test_modules,
        overlays,
        ctx.root_overlay,
        packages_hash,
      )
  })

  let staging_dir = filepath.join(project_root, "build/.gekko_staging")
  use root_iface <- result.try(
    staging.extract_project_interface_with_packages_hash(
      project_root,
      staging_dir,
      include_tests,
      Some(packages_hash),
    ),
  )
  let merged_iface = merge_package_interfaces(root_iface, loaded_deps)

  let dep_tagged =
    list.flat_map(loaded_deps, fn(dep) {
      list.map(dep.modules, fn(entry) {
        let #(mod_name, ast_mod, pre) = entry
        #(dep.package_name, mod_name, ast_mod, pre)
      })
    })
  let root_tagged =
    list.append(src_modules, test_modules)
    |> list.map(fn(entry) {
      let #(mod_name, ast_mod, pre) = entry
      #(project_name, mod_name, ast_mod, pre)
    })
  let all_modules = list.append(dep_tagged, root_tagged)
  let non_mirror_modules =
    list.filter(all_modules, fn(entry) { entry.3.patch_mirror == None })
  let module_pkg_by_name =
    list.fold(all_modules, dict.new(), fn(acc, entry) {
      dict.insert(acc, entry.1, entry.0)
    })

  let ffi_roots =
    list.append(list.map(loaded_deps, fn(dep) { dep.package_root }), [
      project_root,
    ])
  let base_ffi_metadata =
    ffi_meta.scan_package_roots_excluding(
      ffi_roots,
      overlays.patched_source_files,
    )
  use ffi_metadata <- result.try(case scan_module_patches {
    True ->
      scan_patched_metadata(
        base_ffi_metadata,
        all_modules,
        overlays.module_patches,
      )
    False -> Ok(base_ffi_metadata)
  })

  let table =
    symbol_table.index_project_with_overlays(
      project_name,
      all_modules,
      Some(merged_iface),
      overlays.overrides,
      overlays.type_overrides,
      overlays.target_branches,
      ffi_metadata,
    )

  let resolved_pkg_dirs =
    non_mirror_modules
    |> list.map(fn(entry) { entry.1 })
    |> pkg_config.resolve_module_pkg_dirs

  let ir_modules =
    list.map(all_modules, fn(entry) {
      let #(_, mod_name, ast_mod, _) = entry
      desugar.desugar_module(ast_mod, table, mod_name)
      |> tco.optimize_module
    })

  Ok(ProjectAnalysis(
    project_name:,
    version:,
    packages_hash:,
    discovered_deps:,
    loaded_deps:,
    discovered_versions:,
    overlays:,
    root_overlay: ctx.root_overlay,
    all_modules:,
    non_mirror_modules:,
    module_pkg_by_name:,
    all_discovered_mod_keys:,
    pruned_module_count:,
    ffi_metadata:,
    table:,
    resolved_pkg_dirs:,
    ir_modules:,
  ))
}

fn index_discovered_dep_modules(
  project_name: String,
  discovered_deps: List(DiscoveredPkg),
  src_modules: List(#(String, glance.Module, PrepassResult)),
  test_modules: List(#(String, glance.Module, PrepassResult)),
) -> Result(#(Set(String), Dict(String, #(DiscoveredPkg, String)), Int), String) {
  let root_keys =
    list.append(src_modules, test_modules)
    |> list.fold(set.new(), fn(acc, entry) {
      let #(mod_name, _, _) = entry
      acc
      |> set.insert(project_name <> ":" <> mod_name)
      |> set.insert(project_name <> "." <> mod_name)
      |> set.insert(mod_name)
    })
  list.try_fold(discovered_deps, #(root_keys, dict.new(), 0), fn(acc, dep) {
    let #(keys_acc, files_acc, count_acc) = acc
    use files <- result.try(
      loader.discover_module_files(filepath.join(dep.package_root, "src")),
    )
    let #(next_keys, next_files) =
      list.fold(files, #(keys_acc, files_acc), fn(inner, pair) {
        let #(k_acc, f_acc) = inner
        let #(mod_name, file_path) = pair
        let k_acc1 =
          k_acc
          |> set.insert(dep.package_name <> ":" <> mod_name)
          |> set.insert(dep.package_name <> "." <> mod_name)
          |> set.insert(mod_name)
        let f_acc1 = dict.insert(f_acc, mod_name, #(dep, file_path))
        #(k_acc1, f_acc1)
      })
    Ok(#(next_keys, next_files, count_acc + list.length(files)))
  })
}

fn load_reachable_dependencies(
  project_root: String,
  discovered_deps: List(DiscoveredPkg),
  dep_mod_files: Dict(String, #(DiscoveredPkg, String)),
  total_dep_mod_count: Int,
  src_modules: List(#(String, glance.Module, PrepassResult)),
  test_modules: List(#(String, glance.Module, PrepassResult)),
  overlays: ffi_config.MergedOverlays,
  root_overlay: ffi_config.PackageOverlay,
  packages_hash: String,
) -> Result(#(List(LoadedDependency), Int), String) {
  let patch_sources_by_target_mod = build_patch_sources_by_target_mod(overlays)
  let root_modules = list.append(src_modules, test_modules)
  let seed_mods =
    list.flat_map(root_modules, fn(entry) {
      let #(_, ast_mod, pre) = entry
      collect_module_seed_deps(ast_mod, pre, patch_sources_by_target_mod)
    })
  let root_patch_imports =
    dict.fold(root_overlay.module_patches, seed_mods, fn(acc, _k, mp) {
      list.fold(mp.imports, acc, fn(inner, imp) {
        let m = strip_pkg_prefix(imp.package)
        case dict.has_key(dep_mod_files, m) {
          True -> [m, ..inner]
          False -> inner
        }
      })
    })

  use parsed_by_pkg <- result.try(bfs_parse_reachable_modules(
    root_patch_imports,
    set.new(),
    dep_mod_files,
    overlays,
    patch_sources_by_target_mod,
    dict.new(),
  ))

  let reachable_pkgs =
    dict.keys(parsed_by_pkg)
    |> set.from_list
  let active_shim_pkgs =
    list.fold(overlays.shims, set.new(), fn(acc, entry) {
      let #(shim_pkg, meta) = entry
      case set.contains(reachable_pkgs, meta.target) {
        True -> set.insert(acc, shim_pkg)
        False -> acc
      }
    })
  let active_shim_pkgs =
    dict.fold(
      overlays.authorized_shims,
      active_shim_pkgs,
      fn(acc, target, shim) {
        case set.contains(reachable_pkgs, target) {
          True -> set.insert(acc, shim)
          False -> acc
        }
      },
    )

  let selected_entries =
    list.filter_map(discovered_deps, fn(dep) {
      let mods = dict.get(parsed_by_pkg, dep.package_name) |> result.unwrap([])
      let is_active_shim = set.contains(active_shim_pkgs, dep.package_name)
      case mods == [] && !is_active_shim {
        True -> Error(Nil)
        False ->
          Ok(#(dep, list.sort(mods, fn(a, b) { string.compare(a.0, b.0) })))
      }
    })

  let kept_dep_mod_count =
    list.fold(selected_entries, 0, fn(acc, entry) { acc + list.length(entry.1) })
  let pruned_count = case total_dep_mod_count > kept_dep_mod_count {
    True -> total_dep_mod_count - kept_dep_mod_count
    False -> 0
  }

  use loaded <- result.try(loader.stage_loaded_dependencies(
    project_root,
    selected_entries,
    Some(packages_hash),
  ))
  Ok(#(loaded, pruned_count))
}

fn bfs_parse_reachable_modules(
  queue: List(String),
  visited: Set(String),
  dep_mod_files: Dict(String, #(DiscoveredPkg, String)),
  overlays: ffi_config.MergedOverlays,
  patch_sources_by_target_mod: Dict(String, List(String)),
  parsed_by_pkg: Dict(String, List(#(String, glance.Module, PrepassResult))),
) -> Result(Dict(String, List(#(String, glance.Module, PrepassResult))), String) {
  case queue {
    [] -> Ok(parsed_by_pkg)
    [mod_name, ..rest] -> {
      let clean_mod = strip_pkg_prefix(mod_name)
      case set.contains(visited, clean_mod) {
        True ->
          bfs_parse_reachable_modules(
            rest,
            visited,
            dep_mod_files,
            overlays,
            patch_sources_by_target_mod,
            parsed_by_pkg,
          )
        False -> {
          let next_visited = set.insert(visited, clean_mod)
          case dict.get(dep_mod_files, clean_mod) {
            Error(_) ->
              bfs_parse_reachable_modules(
                rest,
                next_visited,
                dep_mod_files,
                overlays,
                patch_sources_by_target_mod,
                parsed_by_pkg,
              )
            Ok(#(pkg, file_path)) -> {
              use parsed <- result.try(loader.parse_module_file(
                clean_mod,
                file_path,
              ))
              let #(_, ast_mod, pre) = parsed
              let existing =
                dict.get(parsed_by_pkg, pkg.package_name) |> result.unwrap([])
              let next_parsed =
                dict.insert(parsed_by_pkg, pkg.package_name, [
                  parsed,
                  ..existing
                ])
              let base_deps =
                collect_module_seed_deps(
                  ast_mod,
                  pre,
                  patch_sources_by_target_mod,
                )
              let self_patch_srcs =
                dict.get(patch_sources_by_target_mod, clean_mod)
                |> result.unwrap([])
              let patch_deps =
                lookup_module_patches(
                  pkg.package_name,
                  clean_mod,
                  overlays.module_patches,
                )
                |> list.flat_map(fn(mp) {
                  list.filter_map(mp.imports, fn(imp) {
                    let m = strip_pkg_prefix(imp.package)
                    case dict.has_key(dep_mod_files, m) {
                      True -> Ok(m)
                      False -> Error(Nil)
                    }
                  })
                })
              let next_queue =
                list.flatten([base_deps, self_patch_srcs, patch_deps, rest])
              bfs_parse_reachable_modules(
                next_queue,
                next_visited,
                dep_mod_files,
                overlays,
                patch_sources_by_target_mod,
                next_parsed,
              )
            }
          }
        }
      }
    }
  }
}

fn collect_module_seed_deps(
  ast_mod: glance.Module,
  pre: PrepassResult,
  patch_sources_by_target_mod: Dict(String, List(String)),
) -> List(String) {
  let imports = list.map(ast_mod.imports, fn(imp) { imp.definition.module })
  let mirror_targets = case pre.patch_mirror {
    Some(info) -> [strip_pkg_prefix(info.target)]
    None -> []
  }
  let patch_srcs =
    list.flat_map(imports, fn(m) {
      dict.get(patch_sources_by_target_mod, m) |> result.unwrap([])
    })
  list.flatten([imports, mirror_targets, patch_srcs])
}

fn build_patch_sources_by_target_mod(
  overlays: ffi_config.MergedOverlays,
) -> Dict(String, List(String)) {
  let acc0 =
    dict.fold(overlays.overrides, dict.new(), fn(acc, key, kind) {
      case kind {
        prepass.GleamPatch(source_module:, ..) ->
          insert_patch_source_for_key(acc, key, source_module)
        _ -> acc
      }
    })
  dict.fold(overlays.gleam_type_patches, acc0, fn(acc, key, gtp) {
    insert_patch_source_for_key(acc, key, gtp.source_module)
  })
}

fn insert_patch_source_for_key(
  acc: Dict(String, List(String)),
  key: String,
  source_module: String,
) -> Dict(String, List(String)) {
  list.fold(extract_target_mod_keys(key), acc, fn(inner, mod_key) {
    let existing = dict.get(inner, mod_key) |> result.unwrap([])
    case list.contains(existing, source_module) {
      True -> inner
      False -> dict.insert(inner, mod_key, [source_module, ..existing])
    }
  })
}

fn extract_target_mod_keys(key: String) -> List(String) {
  let without_pkg = strip_pkg_prefix(key)
  case split_last_dot_local(without_pkg) {
    Error(_) -> []
    Ok(mod_part) ->
      case string.split_once(mod_part, ".") {
        Ok(#(_, rest)) -> [mod_part, rest]
        Error(_) -> [mod_part]
      }
  }
}

fn split_last_dot_local(s: String) -> Result(String, Nil) {
  case string.split(s, ".") {
    [] | [_] -> Error(Nil)
    parts -> {
      let rev = list.reverse(parts)
      case rev {
        [_, ..rest_rev] -> Ok(string.join(list.reverse(rest_rev), "."))
        [] -> Error(Nil)
      }
    }
  }
}

fn strip_pkg_prefix(s: String) -> String {
  case string.split_once(s, ":") {
    Ok(#(_, rhs)) -> rhs
    Error(_) -> s
  }
}

/// Look up any co-located `ModulePatch` entries matching `pkg_name` and `mod_name`.
pub fn lookup_module_patches(
  pkg_name: String,
  mod_name: String,
  module_patches: Dict(String, ffi_config.ModulePatch),
) -> List(ffi_config.ModulePatch) {
  let keys = [
    pkg_name <> ":" <> mod_name,
    pkg_name <> "." <> mod_name,
    mod_name,
  ]
  list.filter_map(keys, fn(k) { dict.get(module_patches, k) })
}

fn merge_package_interfaces(
  root_iface: PackageInterface,
  loaded_deps: List(LoadedDependency),
) -> PackageInterface {
  let dep_modules =
    list.fold(loaded_deps, dict.new(), fn(acc, dep) {
      case dep.interface {
        Some(iface) -> dict.merge(acc, iface.modules)
        None -> acc
      }
    })
  PackageInterface(
    ..root_iface,
    modules: dict.merge(dep_modules, root_iface.modules),
  )
}

fn strip_gleeunit_harness(
  entry: #(String, glance.Module, PrepassResult),
) -> #(String, glance.Module, PrepassResult) {
  let #(mod_name, mod, pre) = entry
  let has_gleeunit_import =
    list.any(mod.imports, fn(def) { def.definition.module == "gleeunit" })
  case has_gleeunit_import {
    False -> entry
    True -> {
      let filtered_imports =
        list.filter(mod.imports, fn(def) { def.definition.module != "gleeunit" })
      let filtered_functions =
        list.filter(mod.functions, fn(def) {
          let func = def.definition
          case func.name == "main" && func.parameters == [] {
            True -> !calls_gleeunit_main(func.body)
            False -> True
          }
        })
      let cleaned_mod =
        glance.Module(
          ..mod,
          imports: filtered_imports,
          functions: filtered_functions,
        )
      #(mod_name, cleaned_mod, pre)
    }
  }
}

fn calls_gleeunit_main(stmts: List(glance.Statement)) -> Bool {
  case stmts {
    [
      glance.Expression(glance.Call(
        function: glance.FieldAccess(
          container: glance.Variable(name: "gleeunit", ..),
          label: "main",
          ..,
        ),
        ..,
      )),
    ] -> True
    _ -> False
  }
}

fn scan_patched_metadata(
  base_meta: FfiMetadata,
  all_modules: List(#(String, String, glance.Module, PrepassResult)),
  module_patches: Dict(String, ffi_config.ModulePatch),
) -> Result(FfiMetadata, String) {
  list.try_fold(all_modules, base_meta, fn(meta_acc, entry) {
    let #(pkg_name, mod_name, _, _) = entry
    let patches = lookup_module_patches(pkg_name, mod_name, module_patches)
    list.try_fold(patches, meta_acc, fn(inner_acc, patch) {
      list.try_fold(patch.files, inner_acc, fn(file_acc, f) {
        use content <- result.try(
          simplifile.read(from: f.source_path)
          |> result.map_error(fn(err) {
            "Failed to read patch MoonBit file "
            <> f.source_path
            <> ": "
            <> simplifile.describe_error(err)
          }),
        )
        Ok(ffi_meta.scan_injected_mbt_source(file_acc, mod_name, content))
      })
    })
  })
}
