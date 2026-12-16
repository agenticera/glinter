import glance
import gleam/string
import glinter/rule

pub fn rule() -> rule.Rule {
  named(name: "trailing_underscore")
}

/// Build the rule under a name the caller chooses. Findings and `// nolint:`
/// comments use that name.
pub fn named(name name: String) -> rule.Rule {
  rule.new(name: name)
  |> rule.with_simple_function_visitor(visitor: check_function)
  |> rule.to_module_rule()
}

fn check_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
) -> List(rule.RuleError) {
  let function = definition.definition
  case string.ends_with(function.name, "_") {
    True -> [
      rule.error(
        message: "Function '"
          <> function.name
          <> "' has a trailing underscore, remove it",
        details: "Trailing underscores on function names are unnecessary in Gleam.",
        location: span,
      ),
    ]
    False -> []
  }
}
