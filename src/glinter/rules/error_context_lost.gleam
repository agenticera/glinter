import glance
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

/// The names `map_error` from gleam/result can be called by in this module:
/// module qualifiers (`result`, or an import alias) and unqualified names.
type Context {
  Context(qualifiers: List(String), unqualified: List(String))
}

pub fn rule() -> rule.Rule {
  named(name: "error_context_lost")
}

/// Build the rule under a name the caller chooses. Findings and `// nolint:`
/// comments use that name.
pub fn named(name name: String) -> rule.Rule {
  rule.new_with_context(
    name: name,
    initial: Context(qualifiers: ["result"], unqualified: []),
  )
  |> rule.with_import_visitor(visitor: track_import)
  |> rule.with_expression_enter_visitor(visitor: fn(expression, span, context) {
    #(check_expression(expression, span, context), context)
  })
  |> rule.to_module_rule()
}

/// Imports are visited before any expression, so the context holds every
/// name for gleam/result's map_error by the time calls are checked.
fn track_import(
  definition: glance.Definition(glance.Import),
  context: Context,
) -> #(List(rule.RuleError), Context) {
  let import_ = definition.definition
  case import_.module {
    "gleam/result" -> {
      let qualifiers = case import_.alias {
        Some(glance.Named(alias)) -> [alias, ..context.qualifiers]
        _ -> context.qualifiers
      }
      let unqualified =
        list.filter_map(import_.unqualified_values, fn(value) {
          case value {
            glance.UnqualifiedImport("map_error", Some(alias)) -> Ok(alias)
            glance.UnqualifiedImport("map_error", None) -> Ok("map_error")
            _ -> Error(Nil)
          }
        })
      #(
        [],
        Context(
          qualifiers: qualifiers,
          unqualified: list.append(unqualified, context.unqualified),
        ),
      )
    }
    _ -> #([], context)
  }
}

fn check_expression(
  expression: glance.Expression,
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case expression {
    // result.map_error with fn(_) { ... } discards the original error.
    // Note: replace_error is NOT flagged — it's the correct tool for
    // upgrading Nil errors (from list.find, int.parse, etc.) into
    // domain errors. If you don't need the original error, replace_error
    // is the right choice.
    glance.Call(_, function, args) -> check_call(function, args, span, context)
    // A capture such as `result.map_error(_, fn(_) { .. })` is a call too.
    glance.FnCapture(_, _, function, before, after) ->
      check_call(function, list.append(before, after), span, context)
    _ -> []
  }
}

fn check_call(
  function: glance.Expression,
  args: List(glance.Field(glance.Expression)),
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case function {
    glance.FieldAccess(_, glance.Variable(_, qualifier), "map_error") ->
      case list.contains(context.qualifiers, qualifier) {
        True -> check_map_error_discard(span, args)
        False -> []
      }
    glance.Variable(_, function) ->
      case list.contains(context.unqualified, function) {
        True -> check_map_error_discard(span, args)
        False -> []
      }
    _ -> []
  }
}

fn check_map_error_discard(
  location: glance.Span,
  args: List(glance.Field(glance.Expression)),
) -> List(rule.RuleError) {
  let has_discard =
    args
    |> list.any(fn(field) {
      case field {
        glance.UnlabelledField(glance.Fn(_, [param], _, _))
        | glance.LabelledField(_, _, glance.Fn(_, [param], _, _)) ->
          case param.name {
            glance.Discarded(_) -> True
            _ -> False
          }
        _ -> False
      }
    })
  case has_discard {
    True -> [
      rule.error(
        message: "result.map_error discards the original error: consider wrapping it instead",
        details: "Discarding the original error loses context for debugging and error handling.",
        location: location,
      ),
    ]
    False -> []
  }
}
