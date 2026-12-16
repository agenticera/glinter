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

/// The longest a check of the corpus may take, in milliseconds. A parallel
/// check takes about 150 ms on a 2025 laptop and a serial one about 3.4 s;
/// the limit is also below eunit's 5 s test timeout.
const limit_ms = 2000

@external(erlang, "glinter_ffi", "monotonic_time_ms")
fn now_ms() -> Int

/// Check a generated corpus of 100,000 lines with every built-in rule and
/// fail when it takes longer than `limit_ms`.
pub fn checks_a_large_corpus_in_time_test() {
  let files = list.map(numbers(file_count), corpus_file)
  let line_count =
    list.fold(files, 0, fn(total, file) {
      total + list.length(string.split(file.source, "\n")) - 1
    })
  let assert True = line_count >= 100_000

  let start = now_ms()
  let report =
    runner.check(
      files: files,
      rules: glinter.built_in_rules(),
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    )
  let elapsed = now_ms() - start
  io.println(
    "\ncorpus: "
    <> int.to_string(line_count)
    <> " lines in "
    <> int.to_string(file_count)
    <> " files checked in "
    <> int.to_string(elapsed)
    <> " ms",
  )

  let assert [] = report.parse_failures
  // Each file has findings, so the check did run the rules.
  let assert True = list.length(report.findings) >= file_count
  let assert True = elapsed <= limit_ms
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
