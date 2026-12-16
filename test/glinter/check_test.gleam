import glance
import gleam/dict
import gleam/list
import glinter/config
import glinter/rule.{SourceFile}
import glinter/runner.{Finding, Policy, RulePolicy}
import glinter/suppression

/// A rule that flags every use of the variable `foo`.
fn foo_rule(severity: rule.Severity) -> rule.Rule {
  rule.new(name: "no_foo")
  |> rule.with_default_severity(severity: severity)
  |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
    case expression {
      glance.Variable(_, "foo") -> [
        rule.error(message: "Found foo", details: "Remove foo", location: span),
      ]
      _ -> []
    }
  })
  |> rule.to_module_rule()
}

/// A project rule that flags every import of `gleam/io`, in any file.
fn io_import_rule() -> rule.Rule {
  rule.new_project(name: "no_io", initial: Nil)
  |> rule.with_module_visitor(builder: fn(schema) {
    schema
    |> rule.with_simple_import_visitor(visitor: fn(import_def) {
      [
        rule.error(
          message: "Found import",
          details: "",
          location: import_def.definition.location,
        ),
      ]
    })
  })
  |> rule.with_module_context(
    from_project_to_module: fn(_pc) { Nil },
    from_module_to_project: fn(_mc, pc) { pc },
  )
  |> rule.to_project_rule()
}

fn file(path: String, source: String) -> rule.SourceFile {
  runner.source_file_from_path(path: path, source: source)
}

fn policy(rules: List(#(String, runner.RulePolicy))) -> runner.Policy {
  Policy(rules: dict.from_list(rules), suppressions: suppression.Lenient)
}

const foo_source = "pub fn main() {\n  foo\n}\n"

pub fn check_applies_roots_and_policy_severity_test() {
  let report =
    runner.check(
      files: [
        file("src/app.gleam", foo_source),
        file("test/app_test.gleam", foo_source),
      ],
      rules: [foo_rule(rule.Error)],
      policy: policy([
        #(
          "no_foo",
          RulePolicy(roots: ["src"], severity: rule.Warning, ignored_paths: []),
        ),
      ]),
    )

  let assert [
    Finding(
      rule: "no_foo",
      severity: rule.Warning,
      file: "src/app.gleam",
      line: 2,
      message: "Found foo",
      details: "Remove foo",
    ),
  ] = report.findings
  let assert [] = report.parse_failures
}

pub fn check_policy_raises_severity_test() {
  let report =
    runner.check(
      files: [file("src/app.gleam", foo_source)],
      rules: [foo_rule(rule.Warning)],
      policy: policy([
        #(
          "no_foo",
          RulePolicy(roots: ["src"], severity: rule.Error, ignored_paths: []),
        ),
      ]),
    )

  let assert [Finding(severity: rule.Error, ..)] = report.findings
}

pub fn check_rule_without_policy_uses_defaults_everywhere_test() {
  let report =
    runner.check(
      files: [
        file("src/app.gleam", foo_source),
        file("test/app_test.gleam", foo_source),
      ],
      rules: [foo_rule(rule.Error)],
      policy: policy([]),
    )

  let assert [
    Finding(file: "src/app.gleam", severity: rule.Error, ..),
    Finding(file: "test/app_test.gleam", severity: rule.Error, ..),
  ] = report.findings
}

pub fn check_policy_off_runs_no_rule_test() {
  let report =
    runner.check(
      files: [file("src/app.gleam", foo_source)],
      rules: [foo_rule(rule.Error)],
      policy: policy([
        #(
          "no_foo",
          RulePolicy(roots: ["src"], severity: rule.Off, ignored_paths: []),
        ),
      ]),
    )

  let assert [] = report.findings
}

pub fn check_ignored_paths_drop_findings_test() {
  let report =
    runner.check(
      files: [
        file("src/app.gleam", foo_source),
        file("src/generated/api.gleam", foo_source),
      ],
      rules: [foo_rule(rule.Error)],
      policy: policy([
        #(
          "no_foo",
          RulePolicy(roots: ["src"], severity: rule.Error, ignored_paths: [
            "src/generated/",
          ]),
        ),
      ]),
    )

  let assert [Finding(file: "src/app.gleam", ..)] = report.findings
}

pub fn check_gives_rules_the_file_context_test() {
  let context_rule =
    rule.module_rule_from_file_fn(
      name: "context",
      default_severity: rule.Warning,
      run: fn(file: rule.SourceFile, _module) {
        [
          rule.error(
            message: file.path <> " " <> file.root <> " " <> file.module_name,
            details: "",
            location: glance.Span(start: 0, end: 0),
          ),
        ]
      },
    )

  let report =
    runner.check(
      files: [
        SourceFile(
          path: "dev/tools/lint.gleam",
          module_name: "tools/lint",
          root: "dev",
          source: "pub fn main() { Nil }",
        ),
      ],
      rules: [context_rule],
      policy: policy([]),
    )

  let assert [Finding(message: "dev/tools/lint.gleam dev tools/lint", ..)] =
    report.findings
}

pub fn check_reports_parse_failures_and_checks_other_files_test() {
  let report =
    runner.check(
      files: [
        file("src/broken.gleam", "pub fn main( {"),
        file("src/app.gleam", foo_source),
      ],
      rules: [foo_rule(rule.Error)],
      policy: policy([]),
    )

  let assert [runner.ParseFailure(file: "src/broken.gleam", ..)] =
    report.parse_failures
  let assert [Finding(file: "src/app.gleam", ..)] = report.findings
}

pub fn check_sorts_findings_by_file_line_and_rule_test() {
  let bar_rule =
    rule.new(name: "a_rule")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      case expression {
        glance.Variable(_, "foo") -> [
          rule.error(message: "a", details: "", location: span),
        ]
        _ -> []
      }
    })
    |> rule.to_module_rule()
  let source = "pub fn main() {\n  foo\n  foo\n}\n"

  let report =
    runner.check(
      files: [file("src/b.gleam", source), file("src/a.gleam", source)],
      rules: [foo_rule(rule.Error), bar_rule],
      policy: policy([]),
    )

  let keys = list.map(report.findings, fn(f) { #(f.file, f.line, f.rule) })
  let assert [
    #("src/a.gleam", 2, "a_rule"),
    #("src/a.gleam", 2, "no_foo"),
    #("src/a.gleam", 3, "a_rule"),
    #("src/a.gleam", 3, "no_foo"),
    #("src/b.gleam", 2, "a_rule"),
    #("src/b.gleam", 2, "no_foo"),
    #("src/b.gleam", 3, "a_rule"),
    #("src/b.gleam", 3, "no_foo"),
  ] = keys
}

pub fn check_keeps_nolint_suppression_test() {
  let source = "pub fn main() {\n  // nolint: no_foo -- reason\n  foo\n}\n"

  let report =
    runner.check(
      files: [file("src/app.gleam", source)],
      rules: [foo_rule(rule.Error)],
      policy: policy([]),
    )

  let assert [] = report.findings
}

pub fn check_applies_policy_to_nolint_findings_test() {
  let source = "pub fn main() {\n  // nolint: no_foo -- reason\n  bar\n}\n"
  let files = [file("src/app.gleam", source)]

  let default_report =
    runner.check(
      files: files,
      rules: [foo_rule(rule.Error)],
      policy: policy([]),
    )
  let assert [
    Finding(rule: "nolint_unused", severity: rule.Warning, line: 2, ..),
  ] = default_report.findings

  let raised_report =
    runner.check(
      files: files,
      rules: [foo_rule(rule.Error)],
      policy: policy([
        #(
          "nolint_unused",
          RulePolicy(roots: ["src"], severity: rule.Error, ignored_paths: []),
        ),
      ]),
    )
  let assert [Finding(rule: "nolint_unused", severity: rule.Error, ..)] =
    raised_report.findings
}

pub fn check_applies_roots_to_project_rules_test() {
  let source = "import gleam/io\n\npub fn main() { io.println(\"\") }\n"

  let report =
    runner.check(
      files: [
        file("src/app.gleam", source),
        file("test/app_test.gleam", source),
      ],
      rules: [io_import_rule()],
      policy: policy([
        #(
          "no_io",
          RulePolicy(roots: ["test"], severity: rule.Error, ignored_paths: []),
        ),
      ]),
    )

  let assert [
    Finding(
      rule: "no_io",
      file: "test/app_test.gleam",
      severity: rule.Error,
      line: 1,
      ..,
    ),
  ] = report.findings
}

pub fn source_file_from_path_test() {
  let assert SourceFile(
    path: "src/my_app/user.gleam",
    module_name: "my_app/user",
    root: "src",
    source: "",
  ) = runner.source_file_from_path(path: "src/my_app/user.gleam", source: "")
}

pub fn run_gives_rules_the_file_context_test() {
  let context_rule =
    rule.module_rule_from_file_fn(
      name: "context",
      default_severity: rule.Warning,
      run: fn(file: rule.SourceFile, _module) {
        [
          rule.error(
            message: file.root <> " " <> file.module_name,
            details: "",
            location: glance.Span(start: 0, end: 0),
          ),
        ]
      },
    )
  let source = "pub fn main() { Nil }"
  let assert Ok(module) = glance.module(source)

  let assert [rule.LintResult(message: "src my_app", ..)] =
    runner.run(
      rules: [context_rule],
      files: [#("src/my_app.gleam", source, module)],
      config: config.default(),
    )
}

pub fn check_applies_roots_and_ignored_paths_to_nolint_findings_test() {
  let source = "pub fn main() {\n  // nolint: no_foo -- reason\n  bar\n}\n"
  let files = [
    file("src/app.gleam", source),
    file("src/generated/api.gleam", source),
    file("test/app_test.gleam", source),
  ]

  let report =
    runner.check(
      files: files,
      rules: [foo_rule(rule.Error)],
      policy: policy([
        #(
          "nolint_unused",
          RulePolicy(roots: ["src"], severity: rule.Warning, ignored_paths: [
            "src/generated/",
          ]),
        ),
      ]),
    )

  let assert [Finding(rule: "nolint_unused", file: "src/app.gleam", ..)] =
    report.findings
}

fn module_names_rule() -> rule.Rule {
  rule.project_rule_from_file_fn(
    name: "module_names",
    default_severity: rule.Warning,
    run: fn(files) {
      list.map(files, fn(entry) {
        let #(file, _module): #(rule.SourceFile, glance.Module) = entry
        #(
          file.path,
          rule.error(
            message: file.root <> " " <> file.module_name,
            details: "",
            location: glance.Span(start: 0, end: 0),
          ),
        )
      })
    },
  )
}

pub fn check_gives_project_rules_the_file_context_test() {
  let report =
    runner.check(
      files: [
        SourceFile(
          path: "dev/tools/lint.gleam",
          module_name: "tools/lint",
          root: "dev",
          source: "pub fn main() { Nil }",
        ),
      ],
      rules: [module_names_rule()],
      policy: policy([]),
    )

  let assert [Finding(rule: "module_names", message: "dev tools/lint", ..)] =
    report.findings
}

pub fn run_gives_project_rules_the_file_context_test() {
  let source = "pub fn main() { Nil }"
  let assert Ok(module) = glance.module(source)

  let assert [rule.LintResult(message: "src my_app/user", ..)] =
    runner.run(
      rules: [module_names_rule()],
      files: [#("src/my_app/user.gleam", source, module)],
      config: config.default(),
    )
}
