import glance
import gleam/list
import glinter/helpers
import glinter/rule

pub fn rule() -> rule.Rule {
  named(name: "unqualified_import")
}

/// Build the rule under a name the caller chooses. Findings and `// nolint:`
/// comments use that name.
pub fn named(name name: String) -> rule.Rule {
  rule.new(name: name)
  |> rule.with_simple_import_visitor(visitor: check_import)
  |> rule.to_module_rule()
}

fn check_import(
  definition: glance.Definition(glance.Import),
) -> List(rule.RuleError) {
  let import_ = definition.definition
  import_.unqualified_values
  |> list.filter_map(fn(uq) {
    // Allow PascalCase constructors (Some, None, Ok, Error, etc.)
    // Only flag snake_case functions and constants. The import alone does
    // not say which of the two a name is, so the message names both.
    case helpers.starts_lowercase(uq.name) {
      True ->
        Ok(rule.error(
          message: "Function or constant '"
            <> uq.name
            <> "' is imported unqualified from '"
            <> import_.module
            <> "', use qualified access instead",
          details: "Use qualified access (e.g., module.function or module.constant) for better readability.",
          location: import_.location,
        ))
      False -> Error(Nil)
    }
  })
}
