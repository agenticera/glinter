import gleam/dict
import gleam/list
import glinter/rule
import glinter/rules/assert_ok_pattern
import glinter/rules/avoid_panic
import glinter/rules/avoid_todo
import glinter/rules/deep_nesting
import glinter/rules/discarded_result
import glinter/rules/division_by_zero
import glinter/rules/duplicate_import
import glinter/rules/echo_rule
import glinter/rules/error_context_lost
import glinter/rules/function_complexity
import glinter/rules/label_possible
import glinter/rules/missing_labels
import glinter/rules/missing_type_annotation
import glinter/rules/module_complexity
import glinter/rules/panic_without_message
import glinter/rules/prefer_guard_clause
import glinter/rules/redundant_case
import glinter/rules/short_variable_name
import glinter/rules/string_inspect
import glinter/rules/stringly_typed_error
import glinter/rules/thrown_away_error
import glinter/rules/todo_without_message
import glinter/rules/trailing_underscore
import glinter/rules/unnecessary_string_concatenation
import glinter/rules/unnecessary_variable
import glinter/rules/unqualified_import
import glinter/rules/unwrap_used
import glinter/runner.{Finding, Policy}
import glinter/suppression

fn check(source: String, rules: List(rule.Rule)) -> List(runner.Finding) {
  runner.check(
    files: [runner.source_file_from_path(path: "src/app.gleam", source: source)],
    rules: rules,
    policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
  ).findings
}

const panic_source =
  "pub fn main() {
  panic as \"entry\"
}

pub fn helper() {
  panic as \"helper\"
}
"

pub fn avoid_panic_named_allows_listed_functions_test() {
  let assert [Finding(rule: "X-1", line: 6, ..)] =
    check(panic_source, [
      avoid_panic.named(
        name: "X-1",
        allowed_functions: ["main"],
        allow_in_external_matches: True,
      ),
    ])
}

pub fn avoid_panic_named_allowance_ends_with_its_function_test() {
  // Functions are visited in reverse source order, so put the allowed
  // function first as well as last.
  let source =
    "pub fn helper() {
  panic as \"helper\"
}

pub fn main() {
  panic as \"entry\"
}

pub fn other() {
  panic as \"other\"
}
"
  let assert [
    Finding(rule: "X-1", line: 2, ..),
    Finding(rule: "X-1", line: 10, ..),
  ] =
    check(source, [
      avoid_panic.named(
        name: "X-1",
        allowed_functions: ["main"],
        allow_in_external_matches: True,
      ),
    ])
}

pub fn avoid_panic_default_allows_no_function_test() {
  let assert [
    Finding(rule: "avoid_panic", line: 2, ..),
    Finding(rule: "avoid_panic", line: 6, ..),
  ] = check(panic_source, [avoid_panic.rule()])
}

pub fn nolint_uses_the_caller_name_test() {
  let source =
    "pub fn helper() {
  // nolint: X-1 -- reason
  panic as \"helper\"
}
"
  let assert [] =
    check(source, [
      avoid_panic.named(
        name: "X-1",
        allowed_functions: [],
        allow_in_external_matches: True,
      ),
    ])

  // The upstream name no longer matches a renamed rule.
  let source =
    "pub fn helper() {
  // nolint: avoid_panic -- reason
  panic as \"helper\"
}
"
  let assert [
    Finding(rule: "nolint_unused", line: 2, ..),
    Finding(rule: "X-1", line: 3, ..),
  ] =
    check(source, [
      avoid_panic.named(
        name: "X-1",
        allowed_functions: [],
        allow_in_external_matches: True,
      ),
    ])
}

pub fn deep_nesting_named_applies_threshold_test() {
  let source =
    "pub fn main() {
  case 1 {
    _ -> 2
  }
}
"
  let assert [] = check(source, [deep_nesting.rule()])
  let assert [Finding(rule: "nest", line: 2, ..)] =
    check(source, [deep_nesting.named(name: "nest", threshold: 1)])
}

pub fn function_complexity_named_applies_threshold_test() {
  let source =
    "pub fn main(x) {
  case x {
    1 -> 1
    _ -> 2
  }
}
"
  let assert [] = check(source, [function_complexity.rule()])
  let assert [Finding(rule: "fc", line: 1, ..)] =
    check(source, [function_complexity.named(name: "fc", threshold: 0)])
}

pub fn module_complexity_named_applies_threshold_test() {
  let source =
    "pub fn main(x) {
  case x {
    1 -> 1
    _ -> 2
  }
}
"
  let assert [] = check(source, [module_complexity.rule()])
  let assert [Finding(rule: "mc", ..)] =
    check(source, [module_complexity.named(name: "mc", threshold: 0)])
}

/// Every stock rule: `rule()` keeps the upstream name, and `named` uses the
/// caller's name and otherwise builds the same rule.
pub fn every_stock_rule_can_be_named_test() {
  let pairs = [
    #(
      assert_ok_pattern.rule(),
      assert_ok_pattern.named(name: "renamed", allowed_functions: ["main"]),
    ),
    #(
      avoid_panic.rule(),
      avoid_panic.named(
        name: "renamed",
        allowed_functions: [],
        allow_in_external_matches: True,
      ),
    ),
    #(avoid_todo.rule(), avoid_todo.named(name: "renamed")),
    #(deep_nesting.rule(), deep_nesting.named(name: "renamed", threshold: 5)),
    #(discarded_result.rule(), discarded_result.named(name: "renamed")),
    #(division_by_zero.rule(), division_by_zero.named(name: "renamed")),
    #(duplicate_import.rule(), duplicate_import.named(name: "renamed")),
    #(echo_rule.rule(), echo_rule.named(name: "renamed")),
    #(error_context_lost.rule(), error_context_lost.named(name: "renamed")),
    #(
      function_complexity.rule(),
      function_complexity.named(name: "renamed", threshold: 10),
    ),
    #(label_possible.rule(), label_possible.named(name: "renamed")),
    #(missing_labels.rule(), missing_labels.named(name: "renamed")),
    #(
      missing_type_annotation.rule(),
      missing_type_annotation.named(name: "renamed"),
    ),
    #(
      module_complexity.rule(),
      module_complexity.named(name: "renamed", threshold: 100),
    ),
    #(
      panic_without_message.rule(),
      panic_without_message.named(name: "renamed"),
    ),
    #(prefer_guard_clause.rule(), prefer_guard_clause.named(name: "renamed")),
    #(redundant_case.rule(), redundant_case.named(name: "renamed")),
    #(short_variable_name.rule(), short_variable_name.named(name: "renamed")),
    #(string_inspect.rule(), string_inspect.named(name: "renamed")),
    #(
      stringly_typed_error.rule(),
      stringly_typed_error.named(name: "renamed", public_only: False),
    ),
    #(thrown_away_error.rule(), thrown_away_error.named(name: "renamed")),
    #(todo_without_message.rule(), todo_without_message.named(name: "renamed")),
    #(trailing_underscore.rule(), trailing_underscore.named(name: "renamed")),
    #(
      unnecessary_string_concatenation.rule(),
      unnecessary_string_concatenation.named(name: "renamed"),
    ),
    #(unnecessary_variable.rule(), unnecessary_variable.named(name: "renamed")),
    #(unqualified_import.rule(), unqualified_import.named(name: "renamed")),
    #(unwrap_used.rule(), unwrap_used.named(name: "renamed")),
  ]

  let upstream_names = list.map(pairs, fn(pair) { rule.name(pair.0) })
  let assert True = list.unique(upstream_names) == upstream_names
  let assert False = list.contains(upstream_names, "renamed")

  list.each(pairs, fn(pair) {
    let #(original, renamed) = pair
    let assert "renamed" = rule.name(renamed)
    let assert True =
      rule.default_severity(renamed) == rule.default_severity(original)
    let assert True =
      rule.is_project_rule(renamed) == rule.is_project_rule(original)
  })
}
