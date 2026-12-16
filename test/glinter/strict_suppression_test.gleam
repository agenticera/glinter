import glance
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import glinter/annotation
import glinter/rule
import glinter/rules/avoid_panic
import glinter/runner.{Finding, Policy, RulePolicy}
import glinter/suppression

const strict =
  suppression.Strict(
    banned_reasons: ["for now", "temporary", "workaround", "todo", "fixme"],
    never_suppressible: ["locked"],
    invalid_name: "bad_nolint",
    unused_name: "unused_nolint",
  )

/// A rule that flags every use of the variable `target`.
fn variable_rule(name: String, target: String) -> rule.Rule {
  rule.new(name: name)
  |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
    case expression {
      glance.Variable(_, n) if n == target -> [
        rule.error(message: "Found " <> target, details: "", location: span),
      ]
      _ -> []
    }
  })
  |> rule.to_module_rule()
}

/// A project rule that flags every import.
fn import_rule() -> rule.Rule {
  rule.new_project(name: "no_import", initial: Nil)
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

fn check_with(
  source: String,
  rules: List(rule.Rule),
  suppressions: suppression.Suppressions,
  rule_policies: List(#(String, runner.RulePolicy)),
) -> List(runner.Finding) {
  runner.check(
    files: [runner.source_file_from_path(path: "src/app.gleam", source: source)],
    rules: rules,
    policy: Policy(
      rules: dict.from_list(rule_policies),
      suppressions: suppressions,
    ),
  ).findings
}

fn check(source: String, rules: List(rule.Rule)) -> List(runner.Finding) {
  check_with(source, rules, strict, [])
}

fn names_and_lines(findings: List(runner.Finding)) -> List(#(String, Int)) {
  list.map(findings, fn(finding) { #(finding.rule, finding.line) })
}

pub fn invalid_comments_give_one_finding_each_and_suppress_nothing_test() {
  let source =
    "pub fn first(items: List(Int)) -> Int {
  case items {
    [item, ..] -> item
    // nolint: avoid_panic
    [] -> panic as \"empty\"
  }
}

pub fn last(items: List(Int)) -> Int {
  case items {
    [item] -> item
    // nolint: -- the list is never empty
    _ -> panic as \"empty\"
  }
}

pub fn port(items: List(Int)) -> Int {
  case items {
    [item] -> item
    // nolint: avoid_panic -- temporary
    _ -> panic as \"bad port\"
  }
}

pub fn single(items: List(Int)) -> Int {
  case items {
    [item] -> item
    // nolint: no_panic -- every caller passes a list of one item
    _ -> panic as \"single called with a list that is not one item\"
  }
}
"

  let assert [
    #("bad_nolint", 4),
    #("avoid_panic", 5),
    #("bad_nolint", 12),
    #("avoid_panic", 13),
    #("bad_nolint", 20),
    #("avoid_panic", 21),
    #("bad_nolint", 28),
    #("avoid_panic", 29),
  ] = names_and_lines(check(source, [avoid_panic.rule()]))
}

pub fn invalid_comment_messages_name_the_problem_test() {
  let source =
    "pub fn f() {
  // nolint: avoid_panic -- Temporary
  panic as \"x\"
}
"
  let assert [
    Finding(
      rule: "bad_nolint",
      severity: rule.Error,
      message: "Invalid nolint comment: its reason contains \"temporary\"",
      ..,
    ),
    Finding(rule: "avoid_panic", ..),
  ] = check(source, [avoid_panic.rule()])
}

pub fn valid_comment_suppresses_test() {
  let source =
    "pub fn first(items: List(Int)) -> Int {
  case items {
    [item, ..] -> item
    // nolint: avoid_panic -- every caller passes the non-empty result of parse_list
    [] -> panic as \"first called with an empty list\"
  }
}
"
  let assert [] = check(source, [avoid_panic.rule()])
}

pub fn comment_stops_only_the_rule_it_names_test() {
  let source =
    "pub fn main() {
  // nolint: rule_a -- reason
  foo
}
"
  let assert [#("rule_b", 3)] =
    names_and_lines(
      check(source, [
        variable_rule("rule_a", "foo"),
        variable_rule("rule_b", "foo"),
      ]),
    )
}

pub fn never_suppressible_rule_cannot_be_suppressed_test() {
  let source =
    "pub fn main() {
  // nolint: locked -- a good reason
  foo
}
"
  let assert [
    Finding(
      rule: "bad_nolint",
      line: 2,
      message: "Invalid nolint comment: it names a rule that cannot be suppressed: locked",
      ..,
    ),
    Finding(rule: "locked", line: 3, ..),
  ] = check(source, [variable_rule("locked", "foo")])
}

pub fn unused_and_stale_comments_are_reported_test() {
  let source =
    "pub fn main() {
  // nolint: rule_a -- nothing here matches
  bar
}

// nolint: rule_a -- followed by a blank line

pub fn other() {
  bar
}
"
  let assert [
    Finding(rule: "unused_nolint", line: 2, severity: rule.Error, ..),
    Finding(rule: "unused_nolint", line: 6, ..),
  ] = check(source, [variable_rule("rule_a", "foo")])
}

pub fn inline_comment_is_invalid_test() {
  let source =
    "pub fn main() {
  foo // nolint: rule_a -- reason
}
"
  let assert [#("bad_nolint", 2), #("rule_a", 2)] =
    names_and_lines(check(source, [variable_rule("rule_a", "foo")]))
}

pub fn comment_may_name_a_rule_that_is_off_test() {
  let source =
    "pub fn main() {
  // nolint: rule_a -- reason
  foo
}
"
  let assert [#("unused_nolint", 2)] =
    names_and_lines(
      check_with(source, [variable_rule("rule_a", "foo")], strict, [
        #(
          "rule_a",
          RulePolicy(roots: ["src"], severity: rule.Off, ignored_paths: []),
        ),
      ]),
    )
}

pub fn policy_sets_comment_finding_severity_and_roots_test() {
  let source =
    "pub fn main() {
  // nolint: rule_a
  foo
}
"
  let assert [
    Finding(rule: "bad_nolint", severity: rule.Warning, ..),
    Finding(rule: "rule_a", ..),
  ] =
    check_with(source, [variable_rule("rule_a", "foo")], strict, [
      #(
        "bad_nolint",
        RulePolicy(roots: ["src"], severity: rule.Warning, ignored_paths: []),
      ),
    ])

  let assert [Finding(rule: "rule_a", ..)] =
    check_with(source, [variable_rule("rule_a", "foo")], strict, [
      #(
        "bad_nolint",
        RulePolicy(roots: ["test"], severity: rule.Error, ignored_paths: []),
      ),
    ])
}

pub fn project_rule_results_use_the_same_suppression_path_test() {
  let source =
    "// nolint: no_import -- the only import of this module
import gleam/io

pub fn main() {
  io.println(\"\")
}
"
  let assert [] = check(source, [import_rule()])
  let assert [] = check_with(source, [import_rule()], suppression.Lenient, [])
}

pub fn lenient_keeps_glinter_behaviour_test() {
  let source =
    "pub fn main() {
  // nolint: rule_a
  foo
  // nolint:
  bar
}
"
  let assert [] =
    check_with(
      source,
      [variable_rule("rule_a", "foo")],
      suppression.Lenient,
      [],
    )
}

pub fn reason_is_read_after_the_first_double_dash_test() {
  let assert [
    annotation.Annotation(
      rules: ["rule_a"],
      reason: Some("see \"a -- b\" -- and more"),
      ..,
    ),
    annotation.Annotation(rules: [], reason: Some("only a reason"), ..),
    annotation.Annotation(rules: ["rule_b"], reason: None, ..),
    annotation.Annotation(rules: ["rule_c"], reason: Some("tight"), ..),
  ] =
    annotation.parse_all(
      "// nolint: rule_a -- see \"a -- b\" -- and more
foo
// nolint: -- only a reason
bar
// nolint: rule_b
baz
// nolint: rule_c --tight
qux
",
    )
}

pub fn second_marker_does_not_hide_a_banned_reason_test() {
  let source =
    "pub fn f() {
  // nolint: avoid_panic -- temporary, see // nolint: docs
  panic as \"x\"
}
"
  let assert [#("bad_nolint", 2), #("avoid_panic", 3)] =
    names_and_lines(check(source, [avoid_panic.rule()]))
  let assert [
    annotation.Annotation(
      reason: Some("temporary, see // nolint: docs"),
      rules: ["avoid_panic"],
      ..,
    ),
  ] = annotation.parse_all(source)
}

pub fn empty_reason_is_invalid_test() {
  let source =
    "pub fn f() {
  // nolint: avoid_panic --
  panic as \"x\"
}
"
  let assert [
    Finding(
      rule: "bad_nolint",
      message: "Invalid nolint comment: it gives no reason after --",
      ..,
    ),
    Finding(rule: "avoid_panic", ..),
  ] = check(source, [avoid_panic.rule()])
}

pub fn banned_texts_match_in_any_letter_case_and_skip_empty_texts_test() {
  let source =
    "pub fn f() {
  // nolint: avoid_panic -- a known WorkAround in the driver
  panic as \"x\"
}
"
  let banned = fn(texts) {
    suppression.Strict(
      banned_reasons: texts,
      never_suppressible: [],
      invalid_name: "bad_nolint",
      unused_name: "unused_nolint",
    )
  }
  let assert [#("bad_nolint", 2), #("avoid_panic", 3)] =
    names_and_lines(
      check_with(source, [avoid_panic.rule()], banned(["WORKAROUND"]), []),
    )
  let assert [] =
    check_with(source, [avoid_panic.rule()], banned(["", "hack"]), [])
}
