import gleam/dict
import gleam/list
import glinter/rule
import glinter/rules/assert_ok_pattern
import glinter/rules/avoid_panic
import glinter/rules/error_context_lost
import glinter/rules/stringly_typed_error
import glinter/runner.{Policy}
import glinter/suppression

fn lines(source: String, r: rule.Rule) -> List(Int) {
  runner.check(
    files: [runner.source_file_from_path(path: "src/app.gleam", source: source)],
    rules: [r],
    policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
  ).findings
  |> list.map(fn(finding) { finding.line })
}

// --- avoid_panic -----------------------------------------------------------

fn strict_panic() -> rule.Rule {
  avoid_panic.named(
    name: "no_panic",
    allowed_functions: ["main"],
    allow_in_external_matches: False,
  )
}

pub fn avoid_panic_reports_panic_in_a_helper_test() {
  let source =
    "pub fn port(text: String) -> Int {
  case int.parse(text) {
    Ok(port) -> port
    Error(Nil) -> panic as \"PORT must be an integer\"
  }
}
"
  let assert [4] = lines(source, strict_panic())
}

pub fn avoid_panic_allows_panic_in_main_test() {
  let source =
    "pub fn port(text: String) -> Result(Int, ConfigError) {
  int.parse(text)
  |> result.replace_error(InvalidPort(text:))
}

pub fn main() -> Nil {
  case port(\"8080\") {
    Ok(port) -> serve(port)
    Error(InvalidPort(text:)) -> panic as { \"invalid port: \" <> text }
  }
}
"
  let assert [] = lines(source, strict_panic())
}

pub fn avoid_panic_external_match_exemption_is_a_setting_test() {
  let source =
    "pub fn value(found: option.Option(Int)) -> Int {
  case found {
    option.Some(value) -> value
    option.None -> panic as \"missing\"
  }
}
"
  let assert [4] = lines(source, strict_panic())
  let assert [] = lines(source, avoid_panic.rule())
}

// --- assert_ok_pattern -----------------------------------------------------

pub fn assert_ok_pattern_reports_let_assert_in_init_test() {
  let source =
    "pub fn init(text: String) -> Settings {
  let assert Ok(limit) = int.parse(text)
  Settings(limit:)
}
"
  let assert [2] =
    lines(
      source,
      assert_ok_pattern.named(name: "no_assert", allowed_functions: ["main"]),
    )
}

pub fn assert_ok_pattern_allows_listed_functions_test() {
  let source =
    "pub fn init(text: String) -> Result(Settings, SettingsError) {
  use limit <- result.try(
    int.parse(text) |> result.replace_error(InvalidLimit(text:)),
  )
  Ok(Settings(limit:))
}

pub fn main() -> Nil {
  let assert Ok(settings) = init(\"10\") as \"the default limit is an integer\"
  run(settings)
}
"
  let assert [] =
    lines(
      source,
      assert_ok_pattern.named(name: "no_assert", allowed_functions: ["main"]),
    )
  let assert [9] =
    lines(
      source,
      assert_ok_pattern.named(name: "no_assert", allowed_functions: ["start"]),
    )
}

pub fn assert_ok_pattern_default_keeps_upstream_details_test() {
  let source = "pub fn helper() {\n  let assert Ok(x) = f()\n  x\n}\n"
  let assert [finding] =
    runner.check(
      files: [
        runner.source_file_from_path(path: "src/app.gleam", source: source),
      ],
      rules: [assert_ok_pattern.rule()],
      policy: Policy(rules: dict.new(), suppressions: suppression.Lenient),
    ).findings
  let assert "Functions should return Result types, not crash internally. If crash-on-failure is appropriate, move the let assert to main() where startup failures are expected. Only main() is allowed to use let assert." =
    finding.details
}

// --- stringly_typed_error --------------------------------------------------

fn string_error(public_only: Bool) -> rule.Rule {
  stringly_typed_error.named(name: "string_error", public_only: public_only)
}

pub fn stringly_typed_error_reports_string_error_test() {
  let source =
    "pub fn parse_port(text: String) -> Result(Int, String) {
  int.parse(text)
  |> result.replace_error(\"not a number: \" <> text)
}
"
  let assert [1] = lines(source, string_error(False))
}

pub fn stringly_typed_error_accepts_custom_error_type_test() {
  let source =
    "pub type PortError {
  NotANumber(text: String)
}

pub fn parse_port(text: String) -> Result(Int, PortError) {
  int.parse(text)
  |> result.replace_error(NotANumber(text:))
}
"
  let assert [] = lines(source, string_error(False))
}

pub fn stringly_typed_error_sees_a_local_string_alias_test() {
  let source =
    "type Reason =
  String

pub fn parse(text: String) -> Result(Int, Reason) {
  Error(text)
}

pub fn other(text: String) -> Result(Int, reason.Reason) {
  Error(text)
}
"
  let assert [4] = lines(source, string_error(False))
  let assert [4] = lines(source, stringly_typed_error.rule())
}

pub fn stringly_typed_error_follows_aliases_of_aliases_test() {
  let source =
    "pub fn parse(text: String) -> Result(Int, Outer) {
  Error(text)
}

pub fn tagged(text: String) -> Result(Int, Tagged(Int)) {
  Error(text)
}

type Outer =
  Inner

type Inner =
  String

type Tagged(a) =
  String
"
  let assert [1, 5] = lines(source, string_error(False))
}

pub fn stringly_typed_error_public_only_skips_private_functions_test() {
  let source =
    "fn parse(text: String) -> Result(Int, String) {
  Error(text)
}

pub fn start() -> Result(Int, Nil) {
  let init = fn() -> Result(Int, String) { Error(\"no\") }
  Error(Nil)
}
"
  let assert [1] = lines(source, string_error(False))
  let assert [] = lines(source, string_error(True))
}

// --- error_context_lost ----------------------------------------------------

pub fn error_context_lost_reports_discarded_error_test() {
  let source =
    "pub fn read_config(path: String) -> Result(String, ConfigError) {
  simplifile.read(path)
  |> result.map_error(fn(_) { InvalidConfig(path:) })
}
"
  let assert [3] = lines(source, error_context_lost.named(name: "keep_cause"))
}

pub fn error_context_lost_accepts_wrapped_error_test() {
  let source =
    "pub fn read_config(path: String) -> Result(String, ConfigError) {
  simplifile.read(path)
  |> result.map_error(fn(cause) { ConfigUnreadable(path:, cause:) })
}
"
  let assert [] = lines(source, error_context_lost.named(name: "keep_cause"))
}

pub fn error_context_lost_follows_import_aliases_test() {
  let source =
    "import gleam/result as res
import gleam/result.{map_error as on_error}
import other

pub fn read(path: String) -> Result(String, ConfigError) {
  simplifile.read(path)
  |> res.map_error(fn(_) { InvalidConfig(path:) })
  |> on_error(fn(_) { InvalidConfig(path:) })
  |> other.map_error(fn(_) { InvalidConfig(path:) })
}
"
  let assert [7, 8] =
    lines(source, error_context_lost.named(name: "keep_cause"))
}

pub fn error_context_lost_checks_map_error_captures_test() {
  let source =
    "import gleam/result as res
import gleam/result.{map_error}

pub fn read(path: String) -> Result(String, ConfigError) {
  let discard = res.map_error(_, fn(_) { InvalidConfig(path:) })
  let also = map_error(_, fn(_) { InvalidConfig(path:) })
  let keep = res.map_error(_, fn(cause) { Unreadable(path:, cause:) })
  simplifile.read(path) |> discard
}
"
  let assert [5, 6] =
    lines(source, error_context_lost.named(name: "keep_cause"))
}
