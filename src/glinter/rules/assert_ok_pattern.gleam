import glance
import gleam/list
import gleam/string
import glinter/rule

type Context {
  Context(allowed_functions: List(String), in_allowed_fn: Bool)
}

pub fn rule() -> rule.Rule {
  named(name: "assert_ok_pattern", allowed_functions: ["main"])
}

/// Build the rule under a name the caller chooses. A `let assert` inside a
/// top-level function named in `allowed_functions` gives no finding.
/// Findings and `// nolint:` comments use the given name.
pub fn named(
  name name: String,
  allowed_functions allowed_functions: List(String),
) -> rule.Rule {
  let details = details(allowed_functions)
  rule.new_with_context(
    name: name,
    initial: Context(allowed_functions: allowed_functions, in_allowed_fn: False),
  )
  |> rule.with_function_visitor(visitor: track_function)
  |> rule.with_statement_visitor(visitor: fn(statement, context) {
    check_statement(statement, context, details)
  })
  |> rule.to_module_rule()
}

fn details(allowed_functions: List(String)) -> String {
  let calls = list.map(allowed_functions, fn(name) { name <> "()" })
  let #(entry, only) = case calls {
    [] -> #("an entry function", "No function is allowed to use let assert.")
    [call] -> #(call, "Only " <> call <> " is allowed to use let assert.")
    [call, ..] -> #(
      call,
      "Only " <> string.join(calls, ", ") <> " are allowed to use let assert.",
    )
  }
  "Functions should return Result types, not crash internally. If crash-on-failure is appropriate, move the let assert to "
  <> entry
  <> " where startup failures are expected. "
  <> only
}

fn track_function(
  definition: glance.Definition(glance.Function),
  _span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  let function = definition.definition
  #(
    [],
    Context(
      ..context,
      in_allowed_fn: list.contains(context.allowed_functions, function.name),
    ),
  )
}

fn check_statement(
  statement: glance.Statement,
  context: Context,
  details: String,
) -> #(List(rule.RuleError), Context) {
  case statement {
    glance.Assignment(kind: glance.LetAssert(_), ..) if context.in_allowed_fn -> #(
      [],
      context,
    )
    glance.Assignment(location: location, kind: glance.LetAssert(_), ..) -> #(
      [
        rule.error(
          message: "let assert crashes on mismatch: return Result and let the caller handle the error",
          details: details,
          location: location,
        ),
      ],
      context,
    )
    _ -> #([], context)
  }
}
