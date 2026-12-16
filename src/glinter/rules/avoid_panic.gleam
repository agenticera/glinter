import glance
import gleam/list
import gleam/option.{Some}
import glinter/helpers
import glinter/rule

type Context {
  /// Depth counter for nested external-type case matches.
  /// 0 = not inside any external-type match.
  /// >0 = inside that many nested case expressions with external constructors.
  /// in_external_fn: True when the function has @external for all targets,
  /// meaning the Gleam body is an unreachable fallback.
  /// allowed_functions: names of functions whose panics are allowed.
  /// in_allowed_fn: True inside one of those functions.
  /// allow_in_external_matches: when False, a panic inside an external
  /// type match is reported like any other.
  Context(
    external_match_depth: Int,
    in_external_fn: Bool,
    allowed_functions: List(String),
    in_allowed_fn: Bool,
    allow_in_external_matches: Bool,
  )
}

pub fn rule() -> rule.Rule {
  named(
    name: "avoid_panic",
    allowed_functions: [],
    allow_in_external_matches: True,
  )
}

/// Build the rule under a name the caller chooses. A panic inside a
/// top-level function named in `allowed_functions` gives no finding. When
/// `allow_in_external_matches` is True, a panic in a case clause that
/// matches a module-qualified constructor (a type you don't control) gives
/// no finding either. Findings and `// nolint:` comments use the given name.
pub fn named(
  name name: String,
  allowed_functions allowed_functions: List(String),
  allow_in_external_matches allow_in_external_matches: Bool,
) -> rule.Rule {
  rule.new_with_context(
    name: name,
    initial: Context(
      external_match_depth: 0,
      in_external_fn: False,
      allowed_functions: allowed_functions,
      in_allowed_fn: False,
      allow_in_external_matches: allow_in_external_matches,
    ),
  )
  |> rule.with_default_severity(severity: rule.Error)
  |> rule.with_function_visitor(visitor: on_function)
  |> rule.with_expression_enter_visitor(visitor: on_enter)
  |> rule.with_expression_exit_visitor(visitor: on_exit)
  |> rule.to_module_rule()
}

fn on_function(
  definition: glance.Definition(glance.Function),
  _span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  #(
    [],
    Context(
      ..context,
      in_external_fn: helpers.has_all_external_targets(definition),
      in_allowed_fn: list.contains(
        context.allowed_functions,
        definition.definition.name,
      ),
    ),
  )
}

fn on_enter(
  expression: glance.Expression,
  span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  case expression {
    glance.Case(_, _, clauses) -> {
      let has_external_patterns =
        list.any(clauses, fn(clause) {
          list.any(clause.patterns, fn(pattern_group) {
            list.any(pattern_group, has_qualified_constructor)
          })
        })
      let new_depth = case has_external_patterns {
        True -> context.external_match_depth + 1
        False -> context.external_match_depth
      }
      #([], Context(..context, external_match_depth: new_depth))
    }

    // Panic inside an external type match is allowed — you're forced
    // to handle variants from a type you don't control.
    glance.Panic(..)
      if context.allow_in_external_matches && context.external_match_depth > 0
    -> #([], context)

    // Panic in an @external fallback body is allowed — the body is
    // unreachable when externals cover all compile targets.
    glance.Panic(..) if context.in_external_fn -> #([], context)

    // Panic in a function the caller allows, such as an entry point.
    glance.Panic(..) if context.in_allowed_fn -> #([], context)

    glance.Panic(..) -> #(
      [
        rule.error(
          message: "Use Result types instead of panic",
          details: "Panics crash the process. Return Result and let the caller decide how to handle the error. If this panic is in an exhaustive match on an external type, consider wrapping the external interface.",
          location: span,
        ),
      ],
      context,
    )

    _ -> #([], context)
  }
}

fn on_exit(
  expression: glance.Expression,
  _span: glance.Span,
  context: Context,
) -> #(List(rule.RuleError), Context) {
  case expression {
    glance.Case(_, _, clauses) -> {
      let has_external_patterns =
        list.any(clauses, fn(clause) {
          list.any(clause.patterns, fn(pattern_group) {
            list.any(pattern_group, has_qualified_constructor)
          })
        })
      let new_depth = case has_external_patterns {
        True -> context.external_match_depth - 1
        False -> context.external_match_depth
      }
      #([], Context(..context, external_match_depth: new_depth))
    }
    _ -> #([], context)
  }
}

/// Check if a pattern uses a qualified constructor (e.g., module.Constructor).
fn has_qualified_constructor(pattern: glance.Pattern) -> Bool {
  case pattern {
    glance.PatternVariant(module: Some(_), ..) -> True
    _ -> False
  }
}
