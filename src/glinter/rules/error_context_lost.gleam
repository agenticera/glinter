import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glinter/rule

/// The names gleam/result's map_error and replace_error can be called by in
/// this module: module qualifiers (`result`, or an import alias) and
/// unqualified names. With `signatures`, replace_error is checked too.
type Context {
  Context(
    qualifiers: List(String),
    unqualified: List(String),
    unqualified_replace_error: List(String),
    signatures: Option(Signatures),
  )
}

/// What tells the error type of a call: the functions of the module being
/// checked, the modules it imports (by qualifier and by unqualified name),
/// and the parsed modules the caller supplied, by module path.
type Signatures {
  Signatures(
    local: glance.Module,
    imported: Dict(String, String),
    unqualified: Dict(String, #(String, String)),
    modules: Dict(String, glance.Module),
  )
}

/// What is known about the error type of a Result expression.
type ErrorType {
  NilError
  /// An error type other than Nil, returned by the function named.
  InformativeError(function: String)
  UnknownError
}

pub fn rule() -> rule.Rule {
  named(name: "error_context_lost")
}

/// Build the rule under a name the caller chooses. Findings and `// nolint:`
/// comments use that name.
pub fn named(name name: String) -> rule.Rule {
  schema(name: name, signatures: None)
  |> rule.to_module_rule()
}

/// Build the rule under a name the caller chooses, and also report
/// `result.replace_error` calls that discard an error:
///
/// - `replace_error(Nil)` always: it either discards an error that is not
///   Nil, or does nothing. It is not reported when the replaced error is
///   known to be Nil.
/// - `replace_error` with any other value when the replaced error is known
///   not to be Nil.
///
/// The replaced error is known from the return annotation of the function
/// that produced it, through `result.map` and `result.try`. Functions of the
/// checked module are always known. Functions of other modules are known
/// when `modules` holds that module, keyed by module path (for example
/// `"gleam/dynamic/decode"`); pass the project's modules and its
/// dependencies' modules.
pub fn named_with_replace_error(
  name name: String,
  modules modules: Dict(String, glance.Module),
) -> rule.Rule {
  rule.module_rule_from_fn(
    name: name,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let signatures =
        Signatures(
          local: module,
          imported: imported_modules(module),
          unqualified: unqualified_values(module),
          modules: modules,
        )
      rule.visit_module(
        module: module,
        schema: schema(name: name, signatures: Some(signatures)),
        source: source,
      ).0
    },
  )
}

fn schema(
  name name: String,
  signatures signatures: Option(Signatures),
) -> rule.ModuleRuleSchema(Context) {
  rule.new_with_context(
    name: name,
    initial: Context(
      qualifiers: ["result"],
      unqualified: [],
      unqualified_replace_error: [],
      signatures: signatures,
    ),
  )
  |> rule.with_import_visitor(visitor: track_import)
  |> rule.with_expression_enter_visitor(visitor: fn(expression, span, context) {
    #(check_expression(expression, span, context), context)
  })
}

/// Imports are visited before any expression, so the context holds every
/// name for gleam/result's map_error and replace_error by the time calls
/// are checked.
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
      #(
        [],
        Context(
          ..context,
          qualifiers: qualifiers,
          unqualified: list.append(
            imported_names(import_, "map_error"),
            context.unqualified,
          ),
          unqualified_replace_error: list.append(
            imported_names(import_, "replace_error"),
            context.unqualified_replace_error,
          ),
        ),
      )
    }
    _ -> #([], context)
  }
}

/// The names an unqualified import of `function` binds.
fn imported_names(import_: glance.Import, function: String) -> List(String) {
  list.filter_map(import_.unqualified_values, fn(value) {
    case value {
      glance.UnqualifiedImport(name, Some(alias)) if name == function ->
        Ok(alias)
      glance.UnqualifiedImport(name, None) if name == function -> Ok(name)
      _ -> Error(Nil)
    }
  })
}

fn check_expression(
  expression: glance.Expression,
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case expression {
    // result.map_error with fn(_) { ... } discards the original error.
    glance.Call(_, function, args) ->
      list.append(
        check_call(function, args, span, context),
        check_replace_error_call(function, args, span, context),
      )
    // A capture such as `result.map_error(_, fn(_) { .. })` is a call too.
    glance.FnCapture(_, _, function, before, after) ->
      list.append(
        check_call(function, list.append(before, after), span, context),
        check_replace_error_capture(function, before, after, span, context),
      )
    glance.BinaryOperator(_, glance.Pipe, input, glance.Call(_, function, args)) ->
      check_replace_error_pipe(input, function, args, span, context)
    _ -> []
  }
}

fn check_call(
  function: glance.Expression,
  args: List(glance.Field(glance.Expression)),
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case is_result_function(function, "map_error", context.unqualified, context) {
    True -> check_map_error_discard(span, args)
    False -> []
  }
}

/// Whether `function` names gleam/result's `name`, qualified or through one
/// of its `unqualified` names.
fn is_result_function(
  function: glance.Expression,
  name: String,
  unqualified: List(String),
  context: Context,
) -> Bool {
  case function {
    glance.FieldAccess(_, glance.Variable(_, qualifier), label) ->
      label == name && list.contains(context.qualifiers, qualifier)
    glance.Variable(_, function) -> list.contains(unqualified, function)
    _ -> False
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

// --- replace_error ----------------------------------------------------------

fn is_replace_error(function: glance.Expression, context: Context) -> Bool {
  is_result_function(
    function,
    "replace_error",
    context.unqualified_replace_error,
    context,
  )
}

/// `result.replace_error(input, error)`. A call with one argument is the
/// right side of a pipe and is checked there.
fn check_replace_error_call(
  function: glance.Expression,
  args: List(glance.Field(glance.Expression)),
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case context.signatures, is_replace_error(function, context) {
    Some(signatures), True ->
      case replace_error_arguments(args) {
        Ok(#(input, error)) ->
          check_replacement(Some(input), error, span, signatures)
        Error(Nil) -> []
      }
    _, _ -> []
  }
}

/// `input |> result.replace_error(error)`.
fn check_replace_error_pipe(
  input: glance.Expression,
  function: glance.Expression,
  args: List(glance.Field(glance.Expression)),
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case context.signatures, is_replace_error(function, context), args {
    Some(signatures), True, [argument] ->
      check_replacement(Some(input), field_item(argument), span, signatures)
    _, _, _ -> []
  }
}

/// `result.replace_error(_, error)`: the input is not known here.
fn check_replace_error_capture(
  function: glance.Expression,
  before: List(glance.Field(glance.Expression)),
  after: List(glance.Field(glance.Expression)),
  span: glance.Span,
  context: Context,
) -> List(rule.RuleError) {
  case context.signatures, is_replace_error(function, context), before, after {
    Some(signatures), True, [], [argument] ->
      check_replacement(None, field_item(argument), span, signatures)
    _, _, _, _ -> []
  }
}

/// The input and the new error of a two-argument call, by position or by
/// the labels `result` and `error`.
fn replace_error_arguments(
  args: List(glance.Field(glance.Expression)),
) -> Result(#(glance.Expression, glance.Expression), Nil) {
  case args {
    [glance.UnlabelledField(input), glance.UnlabelledField(error)]
    | [glance.UnlabelledField(input), glance.LabelledField("error", _, error)]
    | [
        glance.LabelledField("result", _, input),
        glance.LabelledField("error", _, error),
      ]
    | [
        glance.LabelledField("error", _, error),
        glance.LabelledField("result", _, input),
      ] -> Ok(#(input, error))
    _ -> Error(Nil)
  }
}

fn field_item(field: glance.Field(glance.Expression)) -> glance.Expression {
  case field {
    glance.UnlabelledField(item) | glance.LabelledField(_, _, item) -> item
    glance.ShorthandField(label, location) -> glance.Variable(location, label)
  }
}

fn check_replacement(
  input: Option(glance.Expression),
  error: glance.Expression,
  span: glance.Span,
  signatures: Signatures,
) -> List(rule.RuleError) {
  let replaced = case input {
    Some(input) -> error_type(input, signatures, 0)
    None -> UnknownError
  }
  let replaced_with_nil = case error {
    glance.Variable(_, "Nil") -> True
    _ -> False
  }
  case replaced, replaced_with_nil {
    InformativeError(function), _ -> [
      rule.error(
        message: "result.replace_error discards the error that "
          <> function
          <> " returns: consider wrapping it instead",
        details: "Discarding the original error loses context for debugging and error handling.",
        location: span,
      ),
    ]
    UnknownError, True -> [
      rule.error(
        message: "result.replace_error(Nil) discards the original error, or does nothing when that error is already Nil",
        details: "Keep the original error, or remove the call when the error is already Nil.",
        location: span,
      ),
    ]
    NilError, _ | UnknownError, False -> []
  }
}

// --- Error types from return annotations ------------------------------------

/// The deepest chain of `result.map` and `result.try` calls followed.
const max_depth = 32

/// The error type of a Result expression: a call, or a pipe into a call,
/// whose function has a return annotation; `result.map` and `result.try`
/// keep the error type of their input.
fn error_type(
  expression: glance.Expression,
  signatures: Signatures,
  depth: Int,
) -> ErrorType {
  case depth > max_depth, expression {
    True, _ -> UnknownError
    False, glance.Call(_, function, args) ->
      call_error_type(function, unlabelled(args), signatures, depth)
    False,
      glance.BinaryOperator(
        _,
        glance.Pipe,
        input,
        glance.Call(_, function, args),
      )
    -> call_error_type(function, [input, ..unlabelled(args)], signatures, depth)
    False, glance.BinaryOperator(_, glance.Pipe, input, function) ->
      call_error_type(function, [input], signatures, depth)
    False, _ -> UnknownError
  }
}

fn unlabelled(
  args: List(glance.Field(glance.Expression)),
) -> List(glance.Expression) {
  list.filter_map(args, fn(field) {
    case field {
      glance.UnlabelledField(item) -> Ok(item)
      _ -> Error(Nil)
    }
  })
}

fn call_error_type(
  function: glance.Expression,
  args: List(glance.Expression),
  signatures: Signatures,
  depth: Int,
) -> ErrorType {
  case resolve(function, signatures) {
    ResultFunction(name) if name == "map" || name == "try" ->
      case args {
        [input, ..] -> error_type(input, signatures, depth + 1)
        [] -> UnknownError
      }
    Annotated(glance.Function(return: Some(return), ..), module) ->
      case result_error(return, module.type_aliases, 0) {
        Some(error) ->
          classify(error, module.type_aliases, display(function), 0)
        None -> UnknownError
      }
    ResultFunction(_) | Annotated(..) | Unresolved -> UnknownError
  }
}

/// The function a call names.
type Resolved {
  /// A function of gleam/result, known by name without its source.
  ResultFunction(name: String)
  /// A function of the checked module, or a public function of an imported
  /// module in `signatures.modules`, with the module that defines it.
  Annotated(function: glance.Function, module: glance.Module)
  Unresolved
}

fn resolve(function: glance.Expression, signatures: Signatures) -> Resolved {
  let target = case function {
    glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
      case dict.get(signatures.imported, qualifier) {
        Ok(path) -> Ok(#(Some(path), name))
        Error(Nil) -> Error(Nil)
      }
    glance.Variable(_, name) ->
      case dict.get(signatures.unqualified, name) {
        Ok(#(path, original)) -> Ok(#(Some(path), original))
        Error(Nil) -> Ok(#(None, name))
      }
    _ -> Error(Nil)
  }
  case target {
    Ok(#(Some("gleam/result"), name)) -> ResultFunction(name)
    Ok(#(Some(path), name)) ->
      case dict.get(signatures.modules, path) {
        Ok(module) -> annotated(module, name, True)
        Error(Nil) -> Unresolved
      }
    Ok(#(None, name)) -> annotated(signatures.local, name, False)
    Error(Nil) -> Unresolved
  }
}

fn annotated(
  module: glance.Module,
  name: String,
  public_only: Bool,
) -> Resolved {
  case find_function(module, name, public_only) {
    Ok(function) -> Annotated(function, module)
    Error(Nil) -> Unresolved
  }
}

fn find_function(
  module: glance.Module,
  name: String,
  public_only: Bool,
) -> Result(glance.Function, Nil) {
  module.functions
  |> list.map(fn(definition) { definition.definition })
  |> list.find(fn(function) {
    function.name == name
    && { !public_only || function.publicity == glance.Public }
  })
}

/// The error type of a return type that is a Result, directly or through a
/// type alias of the module that defines the function.
fn result_error(
  return: glance.Type,
  aliases: List(glance.Definition(glance.TypeAlias)),
  depth: Int,
) -> Option(glance.Type) {
  case depth > max_depth, return {
    True, _ -> None
    False, glance.NamedType(_, "Result", None, [_, error]) -> Some(error)
    False, glance.NamedType(_, name, None, []) ->
      case find_alias(aliases, name) {
        Ok(aliased) -> result_error(aliased, aliases, depth + 1)
        Error(Nil) -> None
      }
    False, _ -> None
  }
}

fn classify(
  error: glance.Type,
  aliases: List(glance.Definition(glance.TypeAlias)),
  function: String,
  depth: Int,
) -> ErrorType {
  case depth > max_depth, error {
    True, _ -> UnknownError
    False, glance.NamedType(_, "Nil", None, []) -> NilError
    False, glance.VariableType(..) | False, glance.HoleType(..) -> UnknownError
    False, glance.NamedType(_, name, None, []) ->
      case find_alias(aliases, name) {
        Ok(aliased) -> classify(aliased, aliases, function, depth + 1)
        Error(Nil) -> InformativeError(function)
      }
    False, _ -> InformativeError(function)
  }
}

/// The type a parameterless type alias of the module stands for.
fn find_alias(
  aliases: List(glance.Definition(glance.TypeAlias)),
  name: String,
) -> Result(glance.Type, Nil) {
  aliases
  |> list.find(fn(definition) {
    definition.definition.name == name && definition.definition.parameters == []
  })
  |> map_alias
}

fn map_alias(
  found: Result(glance.Definition(glance.TypeAlias), Nil),
) -> Result(glance.Type, Nil) {
  case found {
    Ok(definition) -> Ok(definition.definition.aliased)
    Error(Nil) -> Error(Nil)
  }
}

/// How a call names its function in a message: `decode.run` or `parse`.
fn display(function: glance.Expression) -> String {
  case function {
    glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
      qualifier <> "." <> name
    glance.Variable(_, name) -> name
    _ -> "the call"
  }
}

/// Each module the checked module imports, by the qualifier it is used by:
/// its alias, or the last segment of its path.
fn imported_modules(module: glance.Module) -> Dict(String, String) {
  list.fold(module.imports, dict.new(), fn(imported, definition) {
    let import_ = definition.definition
    let qualifier = case import_.alias {
      Some(glance.Named(alias)) -> Ok(alias)
      Some(glance.Discarded(_)) -> Error(Nil)
      None -> last_segment(import_.module)
    }
    case qualifier {
      Ok(qualifier) -> dict.insert(imported, qualifier, import_.module)
      Error(Nil) -> imported
    }
  })
}

fn last_segment(path: String) -> Result(String, Nil) {
  path
  |> string.split("/")
  |> list.last
}

/// Each unqualified value import, by the name it is used by, with its
/// module path and its name in that module.
fn unqualified_values(
  module: glance.Module,
) -> Dict(String, #(String, String)) {
  list.fold(module.imports, dict.new(), fn(values, definition) {
    let import_ = definition.definition
    list.fold(import_.unqualified_values, values, fn(values, value) {
      let local = case value.alias {
        Some(alias) -> alias
        None -> value.name
      }
      dict.insert(values, local, #(import_.module, value.name))
    })
  })
}
