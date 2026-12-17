import glance
import gleam/dict
import gleam/list
import glinter/rule
import glinter/rules/error_context_lost
import glinter/runner.{Policy}
import glinter/suppression
import glinter/test_helpers

pub fn detects_map_error_with_discard_test() {
  let results =
    test_helpers.lint_string_rule(
      "import gleam/result
pub fn bad(r) { result.map_error(r, fn(_) { \"oops\" }) }",
      error_context_lost.rule(),
    )
  let assert True = list.length(results) == 1
  let assert [result] = results
  let assert True = result.rule == "error_context_lost"
  let assert True = result.severity == rule.Warning
}

pub fn ignores_replace_error_test() {
  let results =
    test_helpers.lint_string_rule(
      "import gleam/result
pub fn ok(r) { result.replace_error(r, \"oops\") }",
      error_context_lost.rule(),
    )
  let assert True = results == []
}

pub fn ignores_map_error_with_named_param_test() {
  let results =
    test_helpers.lint_string_rule(
      "import gleam/result
pub fn ok(r) { result.map_error(r, fn(e) { wrap(e) }) }",
      error_context_lost.rule(),
    )
  let assert True = results == []
}

pub fn ignores_unrelated_calls_test() {
  let results =
    test_helpers.lint_string_rule(
      "import gleam/list
pub fn ok(xs) { list.map(xs, fn(_) { 1 }) }",
      error_context_lost.rule(),
    )
  let assert True = results == []
}

// --- replace_error ---------------------------------------------------------

/// Stand-ins for dependency modules: a decoder that returns a list of
/// errors, a parser that returns Nil, and a module whose Result is an alias.
fn dependency_modules() -> dict.Dict(String, glance.Module) {
  let assert Ok(decode) =
    glance.module(
      "pub type DecodeError { DecodeError(expected: String) }
pub fn run(data: Dynamic, decoder: Decoder(t)) -> Result(t, List(DecodeError)) { todo }
fn hidden(data: Dynamic) -> Result(Int, List(DecodeError)) { todo }",
    )
  let assert Ok(int) =
    glance.module("pub fn parse(text: String) -> Result(Int, Nil) { todo }")
  let assert Ok(store) =
    glance.module(
      "pub type Loaded = Result(String, StoreError)
pub type Missing = Nil
pub fn load(key: String) -> Loaded { todo }
pub fn find(key: String) -> Result(String, Missing) { todo }
pub fn generic(value: a) -> Result(a, e) { todo }",
    )
  dict.from_list([
    #("gleam/dynamic/decode", decode),
    #("gleam/int", int),
    #("app/store", store),
  ])
}

fn replace_error_rule() -> rule.Rule {
  error_context_lost.named_with_replace_error(
    name: "keep_cause",
    modules: dependency_modules(),
  )
}

fn replace_error_lines(source: String) -> List(Int) {
  runner.check(
    files: [runner.source_file_from_path(path: "src/app.gleam", source: source)],
    rules: [replace_error_rule()],
    policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
  ).findings
  |> list.map(fn(finding) { finding.line })
}

pub fn replace_error_nil_is_reported_when_the_error_is_not_known_test() {
  let source =
    "import gleam/result

pub fn first(results: List(Result(Int, Error))) -> List(Int) {
  list.filter_map(results, fn(r) { r |> result.replace_error(Nil) })
}

pub fn second(r: Result(Int, Error)) -> Result(Int, Nil) {
  result.replace_error(r, Nil)
}

pub fn third(results: List(Result(Int, Error))) {
  list.map(results, result.replace_error(_, Nil))
}
"
  let assert [4, 8, 12] = replace_error_lines(source)
}

pub fn replace_error_reports_an_informative_error_of_a_dependency_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn port(data: Dynamic) -> Result(Int, PortError) {
  decode.run(data, decode.int)
  |> result.replace_error(InvalidPort)
}

pub fn ignored(data: Dynamic) -> Result(Int, Nil) {
  decode.run(data, decode.int) |> result.replace_error(Nil)
}

pub fn direct(data: Dynamic) -> Result(Int, PortError) {
  result.replace_error(decode.run(data, decode.int), InvalidPort)
}
"
  let assert [5, 10, 14] = replace_error_lines(source)
}

pub fn replace_error_names_the_function_that_returned_the_error_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn port(data: Dynamic) -> Result(Int, PortError) {
  decode.run(data, decode.int) |> result.replace_error(InvalidPort)
}
"
  let assert [finding] =
    runner.check(
      files: [
        runner.source_file_from_path(path: "src/app.gleam", source: source),
      ],
      rules: [replace_error_rule()],
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    ).findings
  let assert True =
    finding.message
    == "result.replace_error discards the error that decode.run returns: consider wrapping it instead"
}

pub fn replace_error_accepts_a_nil_error_test() {
  let source =
    "import gleam/int
import gleam/result
import app/store

pub fn port(text: String) -> Result(Int, PortError) {
  int.parse(text) |> result.replace_error(InvalidPort(text:))
}

pub fn redundant(text: String) -> Result(Int, Nil) {
  int.parse(text) |> result.replace_error(Nil)
}

pub fn through_an_alias(key: String) -> Result(String, LookupError) {
  store.find(key) |> result.replace_error(NotFound(key:))
}

pub fn local(text: String) -> Result(Int, PortError) {
  digits(text) |> result.replace_error(InvalidPort(text:))
}

fn digits(text: String) -> Result(Int, Nil) {
  int.parse(text)
}
"
  let assert [] = replace_error_lines(source)
}

pub fn replace_error_with_a_value_is_accepted_when_the_error_is_not_known_test() {
  let source =
    "import gleam/result
import app/store
import other/module

pub fn a(r: Result(Int, Error)) -> Result(Int, Failure) {
  r |> result.replace_error(Failure)
}

pub fn b(key: String) -> Result(String, Failure) {
  module.load(key) |> result.replace_error(Failure)
}

pub fn c(key: String) -> Result(String, Failure) {
  store.generic(key) |> result.replace_error(Failure)
}

pub fn d(key: String) -> Result(String, Failure) {
  unannotated(key) |> result.replace_error(Failure)
}

fn unannotated(key) {
  store.load(key)
}
"
  let assert [] = replace_error_lines(source)
}

pub fn replace_error_follows_aliases_imports_and_result_chains_test() {
  let source =
    "import gleam/dynamic/decode as d
import gleam/dynamic/decode.{run as decode_with}
import gleam/result as res
import gleam/result.{replace_error as on_error}
import app/store

pub fn a(data: Dynamic) -> Result(Int, Failure) {
  d.run(data, d.int) |> res.replace_error(Failure)
}

pub fn b(data: Dynamic) -> Result(Int, Failure) {
  decode_with(data, d.int) |> on_error(Failure)
}

pub fn c(data: Dynamic) -> Result(Int, Failure) {
  d.run(data, d.int)
  |> res.map(fn(n) { n + 1 })
  |> res.try(check)
  |> res.replace_error(Failure)
}

pub fn e(key: String) -> Result(String, Failure) {
  store.load(key) |> res.replace_error(Failure)
}

pub fn f(data: Dynamic) -> Result(Int, Failure) {
  local(data) |> res.replace_error(Failure)
}

fn local(data: Dynamic) -> Result(Int, List(d.DecodeError)) {
  d.run(data, d.int)
}
"
  let assert [8, 12, 16, 23, 27] = replace_error_lines(source)
}

pub fn replace_error_does_not_use_private_functions_of_other_modules_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn a(data: Dynamic) -> Result(Int, Failure) {
  decode.hidden(data) |> result.replace_error(Failure)
}
"
  let assert [] = replace_error_lines(source)
}

pub fn named_does_not_check_replace_error_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn a(data: Dynamic) -> Result(Int, Nil) {
  decode.run(data, decode.int) |> result.replace_error(Nil)
}
"
  let assert [] =
    runner.check(
      files: [
        runner.source_file_from_path(path: "src/app.gleam", source: source),
      ],
      rules: [error_context_lost.named(name: "keep_cause")],
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    ).findings
}

pub fn named_with_replace_error_still_reports_map_error_test() {
  let source =
    "import gleam/result

pub fn a(r: Result(Int, Error)) -> Result(Int, Failure) {
  r |> result.map_error(fn(_) { Failure })
}
"
  let assert [4] = replace_error_lines(source)
}
