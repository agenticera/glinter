import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/string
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

pub fn a(r) -> Result(Int, Failure) {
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

pub fn replace_error_reads_annotations_of_parameters_and_variables_test() {
  let source =
    "import gleam/result

pub fn a(r: Result(Int, Error)) -> Result(Int, Failure) {
  r |> result.replace_error(Failure)
}

pub fn b(r: Result(Int, Nil)) -> Result(Int, Nil) {
  r |> result.replace_error(Nil)
}

pub fn c(text: String) -> Result(Int, Failure) {
  let parsed: Result(Int, Error) = parse(text)
  let callback = fn(value: Result(Int, Error)) {
    value |> result.replace_error(Failure)
  }
  callback(parsed) |> result.replace_error(Failure)
  parsed |> result.replace_error(Failure)
}
"
  let assert [finding_a, finding_c, finding_d] =
    runner.check(
      files: [
        runner.source_file_from_path(path: "src/app.gleam", source: source),
      ],
      rules: [replace_error_rule()],
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    ).findings
  let assert True = finding_a.line == 4
  let assert True =
    finding_a.message
    == "result.replace_error discards the error in r: consider wrapping it instead"
  let assert True = finding_c.line == 14
  let assert True = finding_d.line == 17
}

pub fn replace_error_does_not_look_up_a_shadowed_name_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn a(text: String, decode: fn(String) -> Result(Int, Nil)) {
  decode(text) |> result.replace_error(Failure)
}

pub fn b(text: String, parse: fn(String) -> Result(Int, Nil)) {
  parse(text) |> result.replace_error(Failure)
}

pub fn c(text: String) {
  let parse = fn(text) { Ok(text) }
  parse(text) |> result.replace_error(Failure)
}

pub fn d(text: String) {
  case lookup(text) {
    #(parse, _) -> parse(text) |> result.replace_error(Failure)
  }
}

pub fn e(data: Dynamic) {
  use decode <- with_decoder
  decode.run(data) |> result.replace_error(Failure)
}

fn parse(text: String) -> Result(Int, ParseError) {
  todo
}
"
  let assert [] = replace_error_lines(source)
}

pub fn replace_error_follows_type_aliases_across_modules_test() {
  let assert Ok(store) =
    glance.module(
      "import gleam
import app/types.{type Missing}
import app/types as t
pub fn find(key: String) -> Result(String, Missing) { todo }
pub fn lookup(key: String) -> Result(String, t.Missing) { todo }
pub fn get(key: String) -> Result(String, gleam.Nil) { todo }
pub fn load(key: String) -> types.Loaded { todo }
pub fn fail(key: String) -> Result(String, t.StoreError) { todo }",
    )
  let assert Ok(types) =
    glance.module(
      "pub type Missing = Nil
pub type Loaded = Result(String, StoreError)
pub type StoreError { StoreError }",
    )
  let rule =
    error_context_lost.named_with_replace_error(
      name: "keep_cause",
      modules: dict.from_list([#("app/store", store), #("app/types", types)]),
    )
  let source =
    "import gleam/result
import app/store

pub fn a(key: String) {
  store.find(key) |> result.replace_error(Failure)
}

pub fn b(key: String) {
  store.lookup(key) |> result.replace_error(Failure)
}

pub fn c(key: String) {
  store.get(key) |> result.replace_error(Failure)
}

pub fn d(key: String) {
  store.load(key) |> result.replace_error(Failure)
}

pub fn e(key: String) {
  store.fail(key) |> result.replace_error(Failure)
}
"
  let assert [17, 21] =
    runner.check(
      files: [
        runner.source_file_from_path(path: "src/app.gleam", source: source),
      ],
      rules: [rule],
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    ).findings
    |> list.map(fn(finding) { finding.line })
}

pub fn replace_error_accepts_labelled_arguments_and_unqualified_result_functions_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result.{map, try}

pub fn a(data: Dynamic) {
  result.replace_error(error: Failure, result: decode.run(data, decode.int))
}

pub fn b(data: Dynamic) {
  result.replace_error(decode.run(data, decode.int), error: Failure)
}

pub fn c(data: Dynamic) {
  decode.run(data, decode.int)
  |> map(fn(n) { n + 1 })
  |> try(check)
  |> result.replace_error(Failure)
}
"
  let assert [5, 9, 13] = replace_error_lines(source)
}

// --- Other ways to discard an error ----------------------------------------

fn dropped_rule() -> rule.Rule {
  let assert Ok(result) =
    glance.module(
      "pub fn try_recover(result: Result(a, e), with fun: fn(e) -> Result(a, f)) -> Result(a, f) { todo }
pub fn map_error(over result: Result(a, e), with fun: fn(e) -> f) -> Result(a, f) { todo }",
    )
  error_context_lost.named_with_dropped_errors(
    name: "keep_cause",
    modules: dict.insert(dependency_modules(), "gleam/result", result),
  )
}

fn dropped(source: String) -> List(#(Int, String)) {
  runner.check(
    files: [runner.source_file_from_path(path: "src/app.gleam", source: source)],
    rules: [dropped_rule()],
    policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
  ).findings
  |> list.map(fn(finding) { #(finding.line, finding.message) })
}

fn dropped_lines(source: String) -> List(Int) {
  dropped(source) |> list.map(fn(finding) { finding.0 })
}

pub fn error_arm_is_reported_when_the_error_is_informative_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/int

pub fn a(data: Dynamic) -> Int {
  case decode.run(data, decode.int) {
    Ok(n) -> n
    Error(_) -> 0
  }
}

pub fn b(data: Dynamic) -> Int {
  let decoded = decode.run(data, decode.int)
  case decoded {
    Ok(n) -> n
    Error(_ignored) -> 0
  }
}

pub fn c(r: Result(Int, PortError)) -> Int {
  case r {
    Ok(n) -> n
    _ -> 0
  }
}

pub fn d(text: String) -> Int {
  case int.parse(text) {
    Ok(n) -> n
    Error(_) -> 0
  }
}

pub fn e(r: Result(Int, PortError)) -> Int {
  case r {
    Error(OutOfRange(..)) -> 1
    _ -> 0
  }
}

pub fn g(data: Dynamic) -> Int {
  case decode.run(data, decode.int) {
    Ok(n) -> n
    Error(..) -> 0
  }
}

pub fn f(r, data: Dynamic) -> Int {
  case r, decode.run(data, decode.int) {
    Ok(a), Ok(b) -> a + b
    Error(_), _ -> 0
    _, Error(_) -> 1
  }
}
"
  let assert [7, 15, 22, 43, 51] = dropped_lines(source)
}

pub fn error_arm_names_the_error_test() {
  let source =
    "import gleam/dynamic/decode

pub fn a(data: Dynamic) -> Int {
  case decode.run(data, decode.int) {
    Ok(n) -> n
    Error(_) -> 0
  }
}
"
  let assert [
    #(
      6,
      "Error(_) discards the error that decode.run returns: consider keeping it instead",
    ),
  ] = dropped(source)
}

pub fn discarding_functions_are_reported_when_the_error_is_informative_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/list
import gleam/option
import gleam/result as res

pub fn a(data: Dynamic) -> Bool {
  res.is_ok(decode.run(data, decode.int))
}

pub fn b(data: Dynamic) -> Bool {
  decode.run(data, decode.int) |> res.is_error
}

pub fn c(data: Dynamic) -> Int {
  decode.run(data, decode.int) |> res.unwrap(0)
}

pub fn d(data: Dynamic) -> Int {
  decode.run(data, decode.int) |> res.lazy_unwrap(or: fn() { 0 })
}

pub fn e(data: Dynamic) {
  decode.run(data, decode.int) |> option.from_result
}

pub fn f(items: List(Dynamic)) -> List(Int) {
  list.filter_map(items, fn(item) { decode.run(item, decode.int) })
}

pub fn g(items: List(Dynamic)) {
  items |> list.find_map(with: parse)
}

pub fn h(items: List(Dynamic)) {
  list.filter_map(items, decode.run(_, decode.int))
}

pub fn i(data: Dynamic) -> Int {
  decode.run(data, decode.int) |> res.unwrap(_, 0)
}

pub fn j(items: List(Dynamic)) -> List(Int) {
  items |> list.filter_map(_, parse)
}

fn parse(item: Dynamic) -> Result(Int, PortError) {
  todo
}
"
  let assert [7, 11, 15, 19, 23, 27, 31, 35, 39, 43] = dropped_lines(source)
}

pub fn discarding_functions_accept_a_nil_or_unknown_error_test() {
  let source =
    "import gleam/dict
import gleam/int
import gleam/list
import gleam/result

pub fn a(text: String) -> Int {
  int.parse(text) |> result.unwrap(0)
}

pub fn b(texts: List(String)) -> List(Int) {
  list.filter_map(texts, int.parse)
}

pub fn c(texts: List(String)) -> List(Int) {
  list.filter_map(texts, fn(text) { int.parse(text) })
}

pub fn d(r) -> Bool {
  result.is_ok(r)
}

pub fn e(items: List(Dynamic)) -> List(Int) {
  list.filter_map(items, fn(item) -> Result(Int, Nil) { todo })
}

pub fn f(items, decode) {
  list.filter_map(items, decode)
}

pub fn g(data: Dynamic) -> Bool {
  let decode = fn(x) { x }
  result.is_ok(decode.run(data))
}
"
  let assert [] = dropped_lines(source)
}

pub fn discarded_callback_parameter_is_reported_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/int
import gleam/result

fn with_ok(outcome: Result(a, e), otherwise: fn(e) -> b, next: fn(a) -> b) -> b {
  todo
}

pub fn a(data: Dynamic) -> Int {
  with_ok(decode.run(data, decode.int), fn(_) { 0 }, fn(n) { n })
}

pub fn b(data: Dynamic) -> Int {
  decode.run(data, decode.int) |> with_ok(fn(_) { 0 }, fn(n) { n })
}

pub fn c(data: Dynamic) -> Result(Int, Nil) {
  use _ <- result.try_recover(decode.run(data, decode.int))
  Error(Nil)
}

pub fn d(text: String) -> Int {
  with_ok(int.parse(text), fn(_) { 0 }, fn(n) { n })
}

pub fn e(data: Dynamic) -> Int {
  with_ok(decode.run(data, decode.int), fn(error) { log(error) }, fn(_) { 0 })
}

pub fn f(data: Dynamic) -> Result(Int, Failure) {
  result.map_error(decode.run(data, decode.int), fn(_) { Failure })
}
"
  let assert [10, 14, 18, 31] = dropped_lines(source)
}

pub fn replace_error_rule_does_not_report_the_other_forms_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

pub fn a(data: Dynamic) -> Int {
  let decoded = decode.run(data, decode.int)
  let _ = decoded |> result.replace_error(Failure)
  case decode.run(data, decode.int) {
    Ok(n) -> n
    Error(_) -> result.unwrap(decode.run(data, decode.int), 0)
  }
}
"
  let assert [] = replace_error_lines(source)
  let assert [6, 9, 9] = dropped_lines(source)
}

pub fn passed_on_or_bound_errors_and_closure_names_are_not_reported_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/list

const fallback: Result(Int, Nil) = Error(Nil)

pub fn a(data: Dynamic) -> Result(Int, List(DecodeError)) {
  case decode.run(data, decode.int) {
    Error(_) as e -> e
    _ -> Ok(1)
  }
}

pub fn b(data: Dynamic) -> Result(Int, List(DecodeError)) {
  let r = decode.run(data, decode.int)
  case r {
    Error(_) -> r
    Ok(n) -> check(n)
  }
}

pub fn c(items: List(Dynamic)) -> Int {
  list.each(items, fn(item) {
    let fallback = decode.run(item, decode.int)
    fallback
  })
  case fallback {
    Ok(n) -> n
    Error(_) -> 0
  }
}

pub fn d(item: Dynamic) -> Int {
  let _ = {
    let fallback = decode.run(item, decode.int)
    fallback
  }
  case fallback {
    Ok(n) -> n
    Error(_) -> 0
  }
}
"
  let assert [] = dropped_lines(source)
}

pub fn a_callback_that_discards_two_errors_is_reported_once_test() {
  let source =
    "import gleam/dynamic/decode

fn both(a: Result(x, e), b: Result(y, f), cb: fn(e, f) -> z) -> z {
  todo
}

pub fn a(d: Dynamic) -> Int {
  both(decode.run(d, decode.int), decode.run(d, decode.int), fn(_, _) { 0 })
}
"
  let assert [8] = dropped_lines(source)
}

/// Callers match a finding to its construct by location: the pattern, the
/// name of the called function, or the callback.
pub fn findings_are_at_the_pattern_the_function_name_or_the_callback_test() {
  let source =
    "import gleam/dynamic/decode
import gleam/result

fn with_ok(outcome: Result(a, e), otherwise: fn(e) -> b, next: fn(a) -> b) -> b {
  todo
}

pub fn a(data: Dynamic) -> Int {
  case decode.run(data, decode.int) {
    Ok(n) -> n
    Error(_) -> 0
  }
}

pub fn b(data: Dynamic) -> Int {
  decode.run(data, decode.int) |> result.unwrap(0)
}

pub fn c(data: Dynamic) -> Int {
  with_ok(decode.run(data, decode.int), fn(_) { 0 }, fn(n) { n })
}

pub fn d(data: Dynamic) -> Result(Int, Nil) {
  use _ <- result.try_recover(decode.run(data, decode.int))
  Error(Nil)
}
"
  let assert Ok(module) = glance.module(source)
  let starts =
    rule.run_on_module(rule: dropped_rule(), module: module, source: source)
    |> list.map(fn(error) {
      let glance.Span(start:, end:) = rule.error_location(error)
      #(start, end)
    })
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  let at = fn(text) {
    let assert Ok(#(before, _)) = string.split_once(source, text)
    let start = string.byte_size(before)
    #(start, start + string.byte_size(text))
  }
  assert starts
    == [
      at("Error(_)"),
      at("result.unwrap"),
      at("fn(_) { 0 }"),
      #(at("use _").0 + 4, at("use _").1),
    ]
}
