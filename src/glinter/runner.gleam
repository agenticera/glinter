import glance
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option
import gleam/order
import gleam/set
import gleam/string
import glinter/config
import glinter/ignore
import glinter/rule.{type LintResult, type SourceFile, LintResult, SourceFile}
import glinter/source
import glinter/suppression

/// How `check` applies each rule, by rule name, and how it checks
/// `// nolint:` comments. A rule that has no entry runs on every file at its
/// default severity. Findings about comments follow the entry for their
/// name (`nolint_unused`, `nolint_inline`, or the names that
/// `suppression.Strict` sets).
pub type Policy {
  Policy(
    rules: Dict(String, RulePolicy),
    suppressions: suppression.Suppressions,
  )
}

/// Where a rule applies and at what severity.
///
/// - `roots`: the roots (`SourceFile.root`) the rule checks. The rule gives
///   no finding in a file under any other root.
/// - `severity`: the severity of every finding of the rule. `Off` turns the
///   rule off.
/// - `ignored_paths`: path patterns, as in `[tools.glinter.ignore]`, where
///   the rule gives no finding.
pub type RulePolicy {
  RulePolicy(
    roots: List(String),
    severity: rule.Severity,
    ignored_paths: List(String),
  )
}

/// One finding of a `check` run, with the severity that the policy applied.
/// `line` is 1-indexed.
pub type Finding {
  Finding(
    rule: String,
    severity: rule.Severity,
    file: String,
    line: Int,
    message: String,
    details: String,
  )
}

/// A file that `check` could not parse. No rule ran on it.
pub type ParseFailure {
  ParseFailure(file: String, error: glance.Error)
}

/// The result of a `check` run. Findings are sorted by file, line and rule.
pub type Report {
  Report(findings: List(Finding), parse_failures: List(ParseFailure))
}

/// Parse and check files with rules under a policy. Files are parsed and
/// module rules run in parallel per file. Returns the findings; never prints
/// or ends the program.
///
/// Every result of a file, from module and project rules alike, then goes
/// through the policy's `suppressions` once.
pub fn check(
  files files: List(SourceFile),
  rules rules: List(rule.Rule),
  policy policy: Policy,
) -> Report {
  let known_rules = list.map(rules, rule.name)
  let rules = list.filter(rules, fn(r) { rule_enabled(policy, rule.name(r)) })
  let #(module_rules, project_rules) =
    list.partition(rules, fn(r) { !rule.is_project_rule(r) })

  let parsed =
    pmap(
      func: fn(file: SourceFile) {
        case glance.module(file.source) {
          Error(error) -> Error(ParseFailure(file: file.path, error: error))
          Ok(module) ->
            Ok(#(file, module, check_file(file, module, module_rules, policy)))
        }
      },
      items: files,
    )

  let parse_failures =
    list.filter_map(parsed, fn(result) {
      case result {
        Error(failure) -> Ok(failure)
        Ok(_) -> Error(Nil)
      }
    })
  let checked = list.filter_map(parsed, fn(result) { result })
  let project_results = check_project(checked, project_rules, policy)

  // Each process gets only its own file's results: a closure over
  // `project_results` would copy every file's results into every process.
  let entries =
    list.map(checked, fn(entry) {
      let #(file, module, module_results) = entry
      let results = case dict.get(project_results, file.path) {
        Ok(project) -> list.append(module_results, project)
        Error(Nil) -> module_results
      }
      #(file, module, results)
    })
  let findings =
    pmap(
      func: fn(entry: #(SourceFile, glance.Module, List(LintResult))) {
        let #(file, module, results) = entry
        suppression.apply(
          results: results,
          file: file.path,
          source_text: file.source,
          module: module,
          suppressions: policy.suppressions,
          known_rules: known_rules,
        )
        |> list.filter_map(fn(result) { to_finding(result, file, policy) })
      },
      items: entries,
    )
    |> list.flatten()

  Report(
    findings: list.sort(findings, compare_findings),
    parse_failures: parse_failures,
  )
}

fn check_file(
  file: SourceFile,
  module: glance.Module,
  rules: List(rule.Rule),
  policy: Policy,
) -> List(LintResult) {
  rules
  |> list.filter(fn(r) { rule_applies(policy, rule.name(r), file) })
  |> list.flat_map(fn(r) {
    rule.run_on_file(rule: r, file: file, module: module)
    |> list.map(fn(err) { lint_result(file.path, r, err) })
  })
}

/// Run the project rules and return their results by file path. A result
/// for a path that is not a file of the run is dropped.
fn check_project(
  checked: List(#(SourceFile, glance.Module, List(LintResult))),
  rules: List(rule.Rule),
  policy: Policy,
) -> Dict(String, List(LintResult)) {
  let files =
    list.map(checked, fn(entry) {
      let #(file, _, _) = entry
      #(file.path, file)
    })
    |> dict.from_list()
  let project_files =
    list.map(checked, fn(entry) {
      let #(file, module, _) = entry
      #(file, module)
    })

  rules
  |> list.flat_map(fn(r) {
    rule.run_on_project_files(rule: r, files: project_files)
    |> list.filter_map(fn(tagged) {
      let #(path, err) = tagged
      case dict.get(files, path) {
        Error(Nil) -> Error(Nil)
        Ok(file) ->
          case rule_applies(policy, rule.name(r), file) {
            True -> Ok(lint_result(path, r, err))
            False -> Error(Nil)
          }
      }
    })
  })
  |> group_by_file()
}

fn group_by_file(results: List(LintResult)) -> Dict(String, List(LintResult)) {
  list.fold(list.reverse(results), dict.new(), fn(groups, result) {
    dict.upsert(groups, result.file, fn(existing) {
      case existing {
        option.Some(rest) -> [result, ..rest]
        option.None -> [result]
      }
    })
  })
}

fn lint_result(path: String, r: rule.Rule, err: rule.RuleError) -> LintResult {
  LintResult(
    rule: rule.name(r),
    severity: rule.default_severity(r),
    file: path,
    location: rule.error_location(err),
    message: rule.error_message(err),
    details: rule.error_details(err),
  )
}

/// Apply the policy to one result: drop it outside the rule's roots or in
/// its ignored paths, and give it the policy's severity.
fn to_finding(
  result: LintResult,
  file: SourceFile,
  policy: Policy,
) -> Result(Finding, Nil) {
  case rule_applies(policy, result.rule, file) {
    False -> Error(Nil)
    True ->
      Ok(Finding(
        rule: result.rule,
        severity: applied_severity(policy, result.rule, result.severity),
        file: result.file,
        line: source.byte_offset_to_line(file.source, result.location.start),
        message: result.message,
        details: result.details,
      ))
  }
}

fn rule_enabled(policy: Policy, rule_name: String) -> Bool {
  case dict.get(policy.rules, rule_name) {
    Error(Nil) -> True
    Ok(rule_policy) -> rule_policy.severity != rule.Off
  }
}

fn rule_applies(policy: Policy, rule_name: String, file: SourceFile) -> Bool {
  case dict.get(policy.rules, rule_name) {
    Error(Nil) -> True
    Ok(rule_policy) ->
      rule_policy.severity != rule.Off
      && list.contains(rule_policy.roots, file.root)
      && !ignore.is_file_excluded(file.path, rule_policy.ignored_paths)
  }
}

fn applied_severity(
  policy: Policy,
  rule_name: String,
  default: rule.Severity,
) -> rule.Severity {
  case dict.get(policy.rules, rule_name) {
    Error(Nil) -> default
    Ok(rule_policy) -> rule_policy.severity
  }
}

fn compare_findings(a: Finding, b: Finding) -> order.Order {
  string.compare(a.file, b.file)
  |> order.lazy_break_tie(fn() { int.compare(a.line, b.line) })
  |> order.lazy_break_tie(fn() { string.compare(a.rule, b.rule) })
}

/// Describe a project-relative path such as `src/my_app/user.gleam` as a
/// source file: root `src`, module name `my_app/user`.
pub fn source_file_from_path(
  path path: String,
  source source: String,
) -> SourceFile {
  let #(root, module_parts) = case string.split(path, "/") {
    [only] -> #("", [only])
    [root, ..rest] -> #(root, rest)
    [] -> #("", [])
  }
  let name = string.join(module_parts, "/")
  let module_name = case string.ends_with(name, ".gleam") {
    True -> string.drop_end(name, string.length(".gleam"))
    False -> name
  }
  SourceFile(path: path, module_name: module_name, root: root, source: source)
}

/// Run all rules against all files and apply `// nolint:` comments.
/// Module rules run in parallel per file. Project rules run module visitors
/// sequentially, fold contexts, then final eval.
pub fn run(
  rules rules: List(rule.Rule),
  files files: List(#(String, String, glance.Module)),
  config config: config.Config,
) -> List(LintResult) {
  run_unsuppressed(rules: rules, files: files, config: config)
  |> suppress(files: files, config: config)
}

/// Run all rules against all files without applying `// nolint:` comments.
/// Pass the results, together with any other results for these files, to
/// `suppress`.
pub fn run_unsuppressed(
  rules rules: List(rule.Rule),
  files files: List(#(String, String, glance.Module)),
  config config: config.Config,
) -> List(LintResult) {
  let #(module_rules, project_rules) =
    list.partition(rules, fn(r) { !rule.is_project_rule(r) })

  let module_results = run_module_rules(module_rules, files, config)
  let project_results = run_project_rules(project_rules, files, config)

  list.append(module_results, project_results)
}

/// Apply the `// nolint:` comments of each file to all of its results at
/// once, as glinter does by default (`suppression.Lenient`). Results for a
/// file that is not in `files` are kept as they are. `nolint_unused` and
/// `nolint_inline` warnings follow the config's ignore table.
pub fn suppress(
  results results: List(LintResult),
  files files: List(#(String, String, glance.Module)),
  config config: config.Config,
) -> List(LintResult) {
  let groups = group_by_file(results)
  let paths = set.from_list(list.map(files, fn(file) { file.0 }))
  let others =
    list.filter(results, fn(result) { !set.contains(paths, result.file) })

  // Each process gets only its own file's results, as in `check`.
  let entries =
    list.map(files, fn(file) {
      let #(path, source_text, module) = file
      #(path, source_text, module, dict.get(groups, path) |> result_or_empty())
    })
  pmap(
    func: fn(entry: #(String, String, glance.Module, List(LintResult))) {
      let #(path, source_text, module, results) = entry
      suppression.apply(
        results: results,
        file: path,
        source_text: source_text,
        module: module,
        suppressions: suppression.Lenient,
        known_rules: [],
      )
      |> list.filter(fn(result) {
        case result.rule {
          "nolint_unused" | "nolint_inline" ->
            !ignore.is_rule_ignored(path, result.rule, config.ignore)
          _ -> True
        }
      })
    },
    items: entries,
  )
  |> list.flatten()
  |> list.append(others)
}

fn result_or_empty(found: Result(List(LintResult), Nil)) -> List(LintResult) {
  case found {
    Ok(results) -> results
    Error(Nil) -> []
  }
}

fn run_module_rules(
  rules rules: List(rule.Rule),
  files files: List(#(String, String, glance.Module)),
  config config: config.Config,
) -> List(LintResult) {
  pmap(
    func: fn(file) {
      let #(display_path, source_text, module) = file
      rules
      |> list.filter(fn(r) {
        !ignore.is_rule_ignored(display_path, rule.name(r), config.ignore)
      })
      |> list.flat_map(fn(r) {
        rule.run_on_file(
          rule: r,
          file: source_file_from_path(path: display_path, source: source_text),
          module: module,
        )
        |> list.map(fn(err) { lint_result(display_path, r, err) })
      })
    },
    items: files,
  )
  |> list.flatten()
}

fn run_project_rules(
  rules rules: List(rule.Rule),
  files files: List(#(String, String, glance.Module)),
  config config: config.Config,
) -> List(LintResult) {
  let project_files =
    files
    |> list.map(fn(f) {
      let #(display_path, source_text, module) = f
      #(source_file_from_path(path: display_path, source: source_text), module)
    })

  rules
  |> list.flat_map(fn(r) {
    rule.run_on_project_files(rule: r, files: project_files)
    |> list.filter_map(fn(tagged) {
      let #(file, err) = tagged
      case ignore.is_rule_ignored(file, rule.name(r), config.ignore) {
        True -> Error(Nil)
        False -> Ok(lint_result(file, r, err))
      }
    })
  })
}

/// Filter results by nolint annotations without emitting unused warnings.
pub fn filter_annotations(
  results: List(LintResult),
  source_text: String,
  module: glance.Module,
) -> List(LintResult) {
  case results {
    [] -> []
    [first, ..] ->
      suppression.apply(
        results: results,
        file: first.file,
        source_text: source_text,
        module: module,
        suppressions: suppression.Lenient,
        known_rules: [],
      )
      |> list.filter(list.contains(results, _))
  }
}

@external(erlang, "glinter_ffi", "pmap")
fn pmap(func func: fn(a) -> b, items items: List(a)) -> List(b)
