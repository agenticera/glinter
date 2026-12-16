import glance
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

pub fn rule() -> rule.Rule {
  named(name: "stringly_typed_error", public_only: False)
}

/// Build the rule under a name the caller chooses. When `public_only` is
/// True, only public functions are checked. Findings and `// nolint:`
/// comments use the given name.
pub fn named(name name: String, public_only public_only: Bool) -> rule.Rule {
  rule.module_rule_from_fn(
    name: name,
    default_severity: rule.Warning,
    run: fn(module, _source) { check_module(module, public_only) },
  )
}

/// Check each top-level function. An error type counts as String when it
/// is String or a type alias of String defined in the same module.
fn check_module(
  module: glance.Module,
  public_only: Bool,
) -> List(rule.RuleError) {
  let string_aliases = string_aliases(module.type_aliases, [])
  module.functions
  |> list.filter(fn(definition) {
    !public_only || definition.definition.publicity == glance.Public
  })
  |> list.flat_map(fn(definition) {
    check_function(definition, definition.definition.location, string_aliases)
  })
}

/// The names of the module's type aliases that resolve to String, directly
/// or through other aliases in the module. Repeats until no alias is added.
fn string_aliases(
  definitions: List(glance.Definition(glance.TypeAlias)),
  found: List(String),
) -> List(String) {
  let added =
    list.filter_map(definitions, fn(definition) {
      let alias = definition.definition
      case
        !list.contains(found, alias.name)
        && is_string_type(alias.aliased, found)
      {
        True -> Ok(alias.name)
        False -> Error(Nil)
      }
    })
  case added {
    [] -> found
    _ -> string_aliases(definitions, list.append(found, added))
  }
}

fn check_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
  string_aliases: List(String),
) -> List(rule.RuleError) {
  let function = definition.definition
  case function.return {
    Some(glance.NamedType(_, "Result", _, [_, error_type])) ->
      case is_string_type(error_type, string_aliases) {
        True -> [
          rule.error(
            message: "Function '"
              <> function.name
              <> "' uses String as error type: use a custom error type instead",
            details: "Custom error types are pattern-matchable and self-documenting. String errors lose structure.",
            location: span,
          ),
        ]
        False -> []
      }
    _ -> []
  }
}

fn is_string_type(t: glance.Type, string_aliases: List(String)) -> Bool {
  case t {
    glance.NamedType(_, "String", _, []) -> True
    glance.NamedType(_, name, None, _) -> list.contains(string_aliases, name)
    _ -> False
  }
}
