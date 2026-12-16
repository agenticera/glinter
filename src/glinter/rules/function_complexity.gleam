import glance
import gleam/int
import glinter/analysis
import glinter/rule

pub fn rule() -> rule.Rule {
  named(name: "function_complexity", threshold: 10)
}

/// Build the rule under a name the caller chooses, reporting functions with
/// more than `threshold` branches. Findings and `// nolint:` comments use
/// that name.
pub fn named(name name: String, threshold threshold: Int) -> rule.Rule {
  rule.new(name: name)
  |> rule.with_default_severity(severity: rule.Off)
  |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
    check_function(definition, span, threshold)
  })
  |> rule.to_module_rule()
}

fn check_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
  threshold: Int,
) -> List(rule.RuleError) {
  let function = definition.definition
  let count = analysis.count_branches(function.body)
  case count > threshold {
    True -> [
      rule.error(
        message: "Function '"
          <> function.name
          <> "' has a complexity of "
          <> int.to_string(count)
          <> ", consider splitting into smaller functions",
        details: "Complex functions are harder to test and maintain. Consider extracting helper functions.",
        location: span,
      ),
    ]
    False -> []
  }
}
