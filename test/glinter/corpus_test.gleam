import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter
import glinter/rule.{type SourceFile}
import glinter/runner.{Policy}
import glinter/suppression

/// Files in the generated corpus. Each file has `lines_per_file` lines.
const file_count = 1000

const lines_per_file = 100

@external(erlang, "glinter_ffi", "monotonic_time_ms")
fn now_ms() -> Int

@external(erlang, "glinter_corpus_ffi", "schedulers_online")
fn schedulers_online() -> Int

/// An eunit test that may run for up to `seconds`. The timing tests check
/// large corpora several times, which can take longer than the default five
/// seconds on a slow machine; the limit they assert is their own.
pub type Timed

@external(erlang, "glinter_corpus_ffi", "with_timeout")
fn with_timeout(seconds: Int, test_function: fn() -> Nil) -> Timed

/// The longest a check of the corpus may take, in milliseconds. With 8
/// schedulers a check takes about 0.3 s on a 2025 laptop, and a serial check
/// about 3.5 s. With fewer schedulers the parallel check is slower, so the
/// limit is higher; it stays below eunit's 5 s test timeout.
fn limit_ms() -> Int {
  int.min(4500, 6000 / int.clamp(schedulers_online(), min: 1, max: 4))
}

/// Every built-in rule, and a project rule with a finding for every
/// function.
fn rules() -> List(rule.Rule) {
  [every_function_rule(), ..glinter.built_in_rules()]
}

/// Check a generated corpus of 100,000 lines and fail when it takes longer
/// than `limit_ms`.
pub fn checks_a_large_corpus_in_time_test_() -> Timed {
  with_timeout(60, checks_a_large_corpus_in_time)
}

fn checks_a_large_corpus_in_time() -> Nil {
  let files = corpus(file_count)
  let line_count =
    list.fold(files, 0, fn(total, file) {
      total + list.length(string.split(file.source, "\n")) - 1
    })
  let assert True = line_count >= 100_000

  let #(elapsed, report) = timed_check(files, rules())
  io.println(
    "\ncorpus: "
    <> int.to_string(line_count)
    <> " lines in "
    <> int.to_string(file_count)
    <> " files checked in "
    <> int.to_string(elapsed)
    <> " ms with "
    <> int.to_string(schedulers_online())
    <> " schedulers",
  )

  let assert [] = report.parse_failures
  // Each file has findings from the built-in and the project rules.
  let assert True =
    list.count(report.findings, fn(finding) { finding.rule == "every_function" })
    == file_count * 8
  let assert True = elapsed <= limit_ms()
  Nil
}

/// Checking four times as many small files with the project rule takes
/// less than eight times as long. A step whose time grows with the square
/// of the files, or of the findings, takes about sixteen times as long.
/// The built-in rules are left out: their time grows with the files and
/// would hide such a step.
pub fn check_time_grows_linearly_with_files_test_() -> Timed {
  with_timeout(120, check_time_grows_linearly_with_files)
}

fn check_time_grows_linearly_with_files() -> Nil {
  let large = list.map(numbers(16_000), small_file)
  let small = list.take(large, 4000)
  let small_ms = int.max(best_time(small), 1)
  let large_ms = best_time(large)
  io.println(
    "\ncorpus: 4000 small files in "
    <> int.to_string(small_ms)
    <> " ms, 16000 in "
    <> int.to_string(large_ms)
    <> " ms",
  )
  let assert True = large_ms < 8 * small_ms
  Nil
}

fn small_file(n: Int) -> SourceFile {
  let id = int.to_string(n)
  runner.source_file_from_path(
    path: "src/small/module_" <> id <> ".gleam",
    source: "pub fn value_" <> id <> "() -> Int {\n  " <> id <> "\n}\n",
  )
}

fn corpus(count: Int) -> List(SourceFile) {
  list.map(numbers(count), corpus_file)
}

fn timed_check(
  files: List(SourceFile),
  rules: List(rule.Rule),
) -> #(Int, runner.Report) {
  let start = now_ms()
  let report =
    runner.check(
      files: files,
      rules: rules,
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    )
  #(now_ms() - start, report)
}

/// The shortest of three checks of the files with the project rule only.
fn best_time(files: List(SourceFile)) -> Int {
  let rules = [every_function_rule()]
  [1, 2, 3]
  |> list.map(fn(_) { timed_check(files, rules).0 })
  |> list.fold(timed_check(files, rules).0, int.min)
}

fn every_function_rule() -> rule.Rule {
  rule.new_project(name: "every_function", initial: Nil)
  |> rule.with_module_visitor(builder: fn(schema) {
    schema
    |> rule.with_simple_function_visitor(visitor: fn(_definition, span) {
      [rule.error(message: "a function", details: "", location: span)]
    })
  })
  |> rule.with_module_context(
    from_project_to_module: fn(_project) { Nil },
    from_module_to_project: fn(_module, project) { project },
  )
  |> rule.to_project_rule()
}

/// One file of exactly `lines_per_file` lines. Its names depend on `n`, and
/// it has a debug echo, a let assert and a string concatenation.
fn corpus_file(n: Int) -> SourceFile {
  let id = int.to_string(n)
  // Each file but the first imports the one before it and calls it, so
  // cross-module analysis has work to do.
  let previous = int.to_string(n - 1)
  let #(import_previous, call_previous) = case n {
    1 -> #("import gleam/string", "0")
    _ -> #(
      "import corpus/module_" <> previous,
      "module_" <> previous <> ".step_" <> previous <> "_1([])",
    )
  }
  let header = [
    import_previous,
    "import gleam/int",
    "import gleam/list",
    "import gleam/result",
    "",
    "pub type Item" <> id <> " {",
    "  Item" <> id <> "(name: String, count: Int)",
    "}",
    "",
  ]
  let function = fn(k: Int) {
    let name = "step_" <> id <> "_" <> int.to_string(k)
    [
      "pub fn " <> name <> "(items: List(Item" <> id <> ")) -> Int {",
      "  items",
      "  |> list.filter(fn(item) { item.count > " <> int.to_string(k) <> " })",
      "  |> list.map(fn(item) {",
      "    case item.count {",
      "      0 -> 0",
      "      count -> count * " <> int.to_string(k),
      "    }",
      "  })",
      "  |> list.fold(0, int.add)",
      "}",
      "",
    ]
  }
  let footer = [
    "pub fn total_" <> id <> "(text: String) -> Int {",
    "  let assert Ok(value) = int.parse(text)",
    "  echo \"total\" <> \" \" <> text",
    "  result.unwrap(Ok(value), 0) + " <> call_previous,
  ]
  let lines =
    list.flatten([header, ..list.map(numbers(7), function)])
    |> list.append(footer)
  let filler = list.repeat("// filler", lines_per_file - list.length(lines) - 1)
  let lines = list.flatten([lines, filler, ["}"]])
  let path = "src/corpus/module_" <> id <> ".gleam"
  runner.source_file_from_path(
    path: path,
    source: string.join(lines, "\n") <> "\n",
  )
}

/// The numbers from 1 to `last`.
fn numbers(last: Int) -> List(Int) {
  list.repeat(Nil, last) |> list.index_map(fn(_, index) { index + 1 })
}
