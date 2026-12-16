import glance
import gleam/int
import glinter/rule

type Context {
  Context(depth: Int, threshold: Int)
}

pub fn rule() -> rule.Rule {
  named(name: "deep_nesting", threshold: 5)
}

/// Build the rule under a name the caller chooses, reporting nesting deeper
/// than `threshold` levels. Findings and `// nolint:` comments use that name.
pub fn named(name name: String, threshold threshold: Int) -> rule.Rule {
  rule.new_with_context(
    name: name,
    initial: Context(depth: 0, threshold: threshold),
  )
  |> rule.with_function_visitor(visitor: on_function)
  |> rule.with_expression_enter_visitor(visitor: on_enter)
  |> rule.with_expression_exit_visitor(visitor: on_exit)
  |> rule.to_module_rule()
}

/// Reset depth to 1 for each top-level function body (the function body
/// itself counts as the first nesting level, matching V2 behaviour).
fn on_function(
  _definition: glance.Definition(glance.Function),
  _span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  #([], Context(..context, depth: 1))
}

fn on_enter(
  expression: glance.Expression,
  span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  case expression {
    glance.Block(..) | glance.Case(..) | glance.Fn(..) -> {
      let new_depth = context.depth + 1
      // Report only at the exact crossing point (threshold + 1), not deeper.
      // The v3 visitor always recurses into children, unlike the V2 version
      // which stops at the violation. This ensures one report per nesting chain.
      let errors = case new_depth == context.threshold + 1 {
        True -> [
          rule.error(
            message: "Nesting is "
              <> int.to_string(new_depth)
              <> " levels deep, flatten with use callbacks or extract a helper function",
            details: "Deeply nested code is hard to read. For nested case-on-Result chains, flatten with use callbacks (use value <- require_or_redirect(result, url)). For complex logic, extract inner blocks into named helper functions.",
            location: span,
          ),
        ]
        False -> []
      }
      #(errors, Context(..context, depth: new_depth))
    }
    _ -> #([], context)
  }
}

fn on_exit(
  expression: glance.Expression,
  _span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  case expression {
    glance.Block(..) | glance.Case(..) | glance.Fn(..) -> #(
      [],
      Context(..context, depth: context.depth - 1),
    )
    _ -> #([], context)
  }
}
