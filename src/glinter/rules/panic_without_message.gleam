import glance
import gleam/option.{None}
import glinter/rule

pub fn rule() -> rule.Rule {
  named(name: "panic_without_message")
}

/// Build the rule under a name the caller chooses. Findings and `// nolint:`
/// comments use that name.
pub fn named(name name: String) -> rule.Rule {
  rule.new(name: name)
  |> rule.with_simple_expression_visitor(visitor: check_expression)
  |> rule.to_module_rule()
}

fn check_expression(
  expression: glance.Expression,
  span: glance.Span,
) -> List(rule.RuleError) {
  case expression {
    glance.Panic(_, None) -> [
      rule.error(
        message: "Add a message to this panic describing why it should never happen",
        details: "Panic messages help with debugging when the unexpected occurs.",
        location: span,
      ),
    ]
    _ -> []
  }
}
