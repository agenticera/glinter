import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glinter/rule

/// The names gleam/result's map_error and replace_error can be called by in
/// this module: module qualifiers (`result`, or an import alias) and
/// unqualified names. With `signatures`, replace_error is checked too, and
/// `bound` holds the names bound so far in the current function, with their
/// annotation when they have exactly one.
type Context {
  Context(
    qualifiers: List(String),
    unqualified: List(String),
    unqualified_replace_error: List(String),
    signatures: Option(Signatures),
    bound: Dict(String, Option(glance.Type)),
  )
}

/// What tells the error type of a call: the checked module (with its
/// private functions), its unqualified value imports, and the other
/// modules, by module path.
type Signatures {
  Signatures(
    local: Interface,
    unqualified: Dict(String, #(String, String)),
    modules: Dict(String, Interface),
  )
}

/// What the rule reads from a module: the return annotation of each
/// function, its parameterless type aliases, and its imports, which name
/// the modules of the types those mention.
type Interface {
  Interface(
    functions: Dict(String, glance.Type),
    aliases: Dict(String, glance.Type),
    imported: Dict(String, String),
    unqualified_types: Dict(String, #(String, String)),
  )
}

/// What is known about the error type of a Result expression.
type ErrorType {
  NilError
  /// An error type other than Nil. `source` says where it comes from, as
  /// in "that decode.run returns" or "in r".
  InformativeError(source: String)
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
/// - `replace_error(Nil)`, unless the replaced error is known to be Nil: it
///   either discards an error that is not Nil, or does nothing.
/// - `replace_error` with any other value when the replaced error is known
///   not to be Nil.
///
/// The replaced error is known from the return annotation of the function
/// that produced it, through `result.map` and `result.try`, or from the
/// annotation of a parameter or variable. Functions of the checked module
/// are always known. Public functions of other modules are known when
/// `modules` holds that module, keyed by module path (for example
/// `"gleam/dynamic/decode"`); pass the project's modules and its
/// dependencies' modules. Only their signatures and type aliases are kept.
pub fn named_with_replace_error(
  name name: String,
  modules modules: Dict(String, glance.Module),
) -> rule.Rule {
  let interfaces =
    dict.map_values(modules, fn(_, module) { interface(module, True) })
  rule.module_rule_from_fn(
    name: name,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let signatures =
        Signatures(
          local: interface(module, False),
          unqualified: unqualified_values(module),
          modules: interfaces,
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
  let schema =
    rule.new_with_context(
      name: name,
      initial: Context(
        qualifiers: ["result"],
        unqualified: [],
        unqualified_replace_error: [],
        signatures: signatures,
        bound: dict.new(),
      ),
    )
    |> rule.with_import_visitor(visitor: track_import)
  case signatures {
    None ->
      schema
      |> rule.with_expression_enter_visitor(
        visitor: fn(expression, span, context) {
          #(check_expression(expression, span, context), context)
        },
      )
    Some(_) ->
      schema
      |> rule.with_function_visitor(visitor: fn(definition, _span, context) {
        #([], Context(..context, bound: parameters(definition.definition)))
      })
      |> rule.with_statement_visitor(visitor: fn(statement, context) {
        #([], bind_statement(statement, context))
      })
      |> rule.with_expression_enter_visitor(
        visitor: fn(expression, span, context) {
          let context = bind_expression(expression, context)
          #(check_expression(expression, span, context), context)
        },
      )
  }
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
          check_replacement(Some(input), error, span, signatures, context)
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
      check_replacement(
        Some(input),
        field_item(argument),
        span,
        signatures,
        context,
      )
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
      check_replacement(None, field_item(argument), span, signatures, context)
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
  context: Context,
) -> List(rule.RuleError) {
  let replaced = case input {
    Some(input) -> error_type(input, signatures, context.bound, 0)
    None -> UnknownError
  }
  let replaced_with_nil = case error {
    glance.Variable(_, "Nil") -> True
    _ -> False
  }
  case replaced, replaced_with_nil {
    InformativeError(source), _ -> [
      rule.error(
        message: "result.replace_error discards the error "
          <> source
          <> ": consider wrapping it instead",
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

// --- Names bound in the current function -------------------------------------

/// A name bound in the current function hides a module function or an
/// import of the same name, so a call on it is not looked up. A name bound
/// more than once has no single annotation.
fn bind(
  bound: Dict(String, Option(glance.Type)),
  name: String,
  annotation: Option(glance.Type),
) -> Dict(String, Option(glance.Type)) {
  case dict.has_key(bound, name) {
    True -> dict.insert(bound, name, None)
    False -> dict.insert(bound, name, annotation)
  }
}

fn parameters(function: glance.Function) -> Dict(String, Option(glance.Type)) {
  list.fold(function.parameters, dict.new(), fn(bound, parameter) {
    case parameter.name {
      glance.Named(name) -> bind(bound, name, parameter.type_)
      glance.Discarded(_) -> bound
    }
  })
}

fn bind_statement(statement: glance.Statement, context: Context) -> Context {
  let bound = case statement {
    glance.Assignment(pattern: glance.PatternVariable(_, name), annotation:, ..) ->
      bind(context.bound, name, annotation)
    glance.Assignment(pattern:, ..) -> bind_pattern(context.bound, pattern)
    glance.Use(patterns:, ..) ->
      list.fold(patterns, context.bound, fn(bound, use_pattern) {
        case use_pattern.pattern {
          glance.PatternVariable(_, name) ->
            bind(bound, name, use_pattern.annotation)
          pattern -> bind_pattern(bound, pattern)
        }
      })
    _ -> context.bound
  }
  Context(..context, bound: bound)
}

fn bind_expression(expression: glance.Expression, context: Context) -> Context {
  case context.signatures, expression {
    Some(_), glance.Fn(_, arguments, _, _) ->
      Context(
        ..context,
        bound: list.fold(arguments, context.bound, fn(bound, argument) {
          case argument.name {
            glance.Named(name) -> bind(bound, name, argument.type_)
            glance.Discarded(_) -> bound
          }
        }),
      )
    Some(_), glance.Case(_, _, clauses) ->
      Context(
        ..context,
        bound: list.fold(clauses, context.bound, fn(bound, clause) {
          clause.patterns
          |> list.flatten
          |> list.fold(bound, bind_pattern)
        }),
      )
    _, _ -> context
  }
}

/// Bind every name a pattern binds, with no annotation.
fn bind_pattern(
  bound: Dict(String, Option(glance.Type)),
  pattern: glance.Pattern,
) -> Dict(String, Option(glance.Type)) {
  case pattern {
    glance.PatternVariable(_, name) -> bind(bound, name, None)
    glance.PatternAssignment(_, inner, name) ->
      bind_pattern(bind(bound, name, None), inner)
    glance.PatternTuple(_, elements) -> list.fold(elements, bound, bind_pattern)
    glance.PatternList(_, elements, tail) -> {
      let bound = list.fold(elements, bound, bind_pattern)
      case tail {
        Some(tail) -> bind_pattern(bound, tail)
        None -> bound
      }
    }
    glance.PatternConcatenate(_, _, prefix_name, rest_name) -> {
      let bound = case prefix_name {
        Some(glance.Named(name)) -> bind(bound, name, None)
        _ -> bound
      }
      case rest_name {
        glance.Named(name) -> bind(bound, name, None)
        glance.Discarded(_) -> bound
      }
    }
    glance.PatternBitString(_, segments) ->
      list.fold(segments, bound, fn(bound, segment) {
        bind_pattern(bound, segment.0)
      })
    glance.PatternVariant(_, _, _, arguments, _) ->
      list.fold(arguments, bound, fn(bound, argument) {
        case argument {
          glance.LabelledField(_, _, item) | glance.UnlabelledField(item) ->
            bind_pattern(bound, item)
          glance.ShorthandField(label, _) -> bind(bound, label, None)
        }
      })
    glance.PatternInt(..)
    | glance.PatternFloat(..)
    | glance.PatternString(..)
    | glance.PatternDiscard(..) -> bound
  }
}

// --- Error types from annotations ------------------------------------------

/// The deepest chain of `result.map` and `result.try` calls, or of type
/// aliases, followed.
const max_depth = 32

/// The error type of a Result expression: a call, or a pipe into a call,
/// whose function has a return annotation; `result.map` and `result.try`
/// keep the error type of their input; or a name bound with an annotation.
fn error_type(
  expression: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Option(glance.Type)),
  depth: Int,
) -> ErrorType {
  case depth > max_depth, expression {
    True, _ -> UnknownError
    False, glance.Variable(_, name) ->
      case dict.get(bound, name) {
        Ok(Some(annotation)) ->
          annotated_error(
            annotation,
            signatures.local,
            "in " <> name,
            signatures,
          )
        _ -> UnknownError
      }
    False, glance.Call(_, function, args) ->
      call_error_type(function, unlabelled(args), signatures, bound, depth)
    False,
      glance.BinaryOperator(
        _,
        glance.Pipe,
        input,
        glance.Call(_, function, args),
      )
    ->
      call_error_type(
        function,
        [input, ..unlabelled(args)],
        signatures,
        bound,
        depth,
      )
    False, glance.BinaryOperator(_, glance.Pipe, input, function) ->
      call_error_type(function, [input], signatures, bound, depth)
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
  bound: Dict(String, Option(glance.Type)),
  depth: Int,
) -> ErrorType {
  case resolve(function, signatures, bound) {
    ResultFunction(name) if name == "map" || name == "try" ->
      case args {
        [input, ..] -> error_type(input, signatures, bound, depth + 1)
        [] -> UnknownError
      }
    Annotated(return, interface) ->
      annotated_error(
        return,
        interface,
        "that " <> display(function) <> " returns",
        signatures,
      )
    ResultFunction(_) | Unresolved -> UnknownError
  }
}

/// The error type of a Result type written in `interface`'s module.
fn annotated_error(
  annotation: glance.Type,
  interface: Interface,
  source: String,
  signatures: Signatures,
) -> ErrorType {
  case result_error(annotation, interface, signatures, 0) {
    Some(#(error, interface)) ->
      classify(error, interface, source, signatures, 0)
    None -> UnknownError
  }
}

/// The function a call names.
type Resolved {
  /// A function of gleam/result, known by name without its source.
  ResultFunction(name: String)
  /// A function of the checked module, or a public function of an imported
  /// module in `signatures.modules`: its return annotation, and the module
  /// it is written in.
  Annotated(return: glance.Type, interface: Interface)
  Unresolved
}

fn resolve(
  function: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Option(glance.Type)),
) -> Resolved {
  let target = case function {
    glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
      case dict.has_key(bound, qualifier) {
        True -> Error(Nil)
        False ->
          case dict.get(signatures.local.imported, qualifier) {
            Ok(path) -> Ok(#(Some(path), name))
            Error(Nil) -> Error(Nil)
          }
      }
    glance.Variable(_, name) ->
      case dict.has_key(bound, name), dict.get(signatures.unqualified, name) {
        True, _ -> Error(Nil)
        False, Ok(#(path, original)) -> Ok(#(Some(path), original))
        False, Error(Nil) -> Ok(#(None, name))
      }
    _ -> Error(Nil)
  }
  case target {
    Ok(#(Some("gleam/result"), name)) -> ResultFunction(name)
    Ok(#(Some(path), name)) ->
      case dict.get(signatures.modules, path) {
        Ok(interface) -> annotated(interface, name)
        Error(Nil) -> Unresolved
      }
    Ok(#(None, name)) -> annotated(signatures.local, name)
    Error(Nil) -> Unresolved
  }
}

fn annotated(interface: Interface, name: String) -> Resolved {
  case dict.get(interface.functions, name) {
    Ok(return) -> Annotated(return, interface)
    Error(Nil) -> Unresolved
  }
}

/// The module a type written in `interface`'s module names, and the name
/// it has there: `Name` (an alias of the module, or an unqualified type
/// import), or `module.Name`. Prelude types such as Nil and Result are in
/// the module `gleam`.
fn type_origin(
  module: Option(String),
  name: String,
  interface: Interface,
) -> Result(#(String, String), Nil) {
  case module {
    Some(qualifier) ->
      case dict.get(interface.imported, qualifier) {
        Ok(path) -> Ok(#(path, name))
        Error(Nil) -> Error(Nil)
      }
    None ->
      case dict.get(interface.unqualified_types, name) {
        Ok(origin) -> Ok(origin)
        Error(Nil) -> Ok(#("gleam", name))
      }
  }
}

/// The alias that a parameterless type names, and the module it is
/// written in: an alias of `interface`'s module, or of an imported module
/// in `signatures.modules`.
fn alias(
  module: Option(String),
  name: String,
  interface: Interface,
  signatures: Signatures,
) -> Result(#(glance.Type, Interface), Nil) {
  case module, dict.get(interface.aliases, name) {
    None, Ok(aliased) -> Ok(#(aliased, interface))
    _, _ ->
      case type_origin(module, name, interface) {
        Ok(#(path, original)) ->
          case dict.get(signatures.modules, path) {
            Ok(other) ->
              dict.get(other.aliases, original)
              |> result_with(other)
            Error(Nil) -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
  }
}

fn result_with(
  found: Result(glance.Type, Nil),
  interface: Interface,
) -> Result(#(glance.Type, Interface), Nil) {
  case found {
    Ok(aliased) -> Ok(#(aliased, interface))
    Error(Nil) -> Error(Nil)
  }
}

/// The error type of a return type that is a Result, directly or through
/// parameterless type aliases, with the module it is written in.
fn result_error(
  return: glance.Type,
  interface: Interface,
  signatures: Signatures,
  depth: Int,
) -> Option(#(glance.Type, Interface)) {
  case depth > max_depth, return {
    True, _ -> None
    False, glance.NamedType(_, "Result", module, [_, error]) ->
      case type_origin(module, "Result", interface) {
        Ok(#("gleam", "Result")) -> Some(#(error, interface))
        _ -> None
      }
    False, glance.NamedType(_, name, module, []) ->
      case alias(module, name, interface, signatures) {
        Ok(#(aliased, other)) ->
          result_error(aliased, other, signatures, depth + 1)
        Error(Nil) -> None
      }
    False, _ -> None
  }
}

fn classify(
  error: glance.Type,
  interface: Interface,
  source: String,
  signatures: Signatures,
  depth: Int,
) -> ErrorType {
  case depth > max_depth, error {
    True, _ -> UnknownError
    False, glance.VariableType(..) | False, glance.HoleType(..) -> UnknownError
    False, glance.NamedType(_, name, module, []) ->
      case alias(module, name, interface, signatures) {
        Ok(#(aliased, other)) ->
          classify(aliased, other, source, signatures, depth + 1)
        Error(Nil) ->
          case type_origin(module, name, interface) {
            Ok(#("gleam", "Nil")) -> NilError
            _ -> InformativeError(source)
          }
      }
    False, _ -> InformativeError(source)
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

// --- Module interfaces -------------------------------------------------------

/// The interface of a module: the return annotations of its functions
/// (only public ones when `public_only`), its parameterless type aliases,
/// and its imports.
fn interface(module: glance.Module, public_only: Bool) -> Interface {
  Interface(
    functions: list.fold(
      module.functions,
      dict.new(),
      fn(functions, definition) {
        let function = definition.definition
        case
          function.return,
          !public_only || function.publicity == glance.Public
        {
          Some(return), True -> dict.insert(functions, function.name, return)
          _, _ -> functions
        }
      },
    ),
    aliases: list.fold(module.type_aliases, dict.new(), fn(aliases, definition) {
      let alias = definition.definition
      case alias.parameters {
        [] -> dict.insert(aliases, alias.name, alias.aliased)
        _ -> aliases
      }
    }),
    imported: imported_modules(module),
    unqualified_types: unqualified_imports(module, fn(import_) {
      import_.unqualified_types
    }),
  )
}

/// Each module the module imports, by the qualifier it is used by: its
/// alias, or the last segment of its path. The prelude module `gleam` is
/// always known by its name.
fn imported_modules(module: glance.Module) -> Dict(String, String) {
  list.fold(
    module.imports,
    dict.from_list([#("gleam", "gleam")]),
    fn(imported, definition) {
      let import_ = definition.definition
      let qualifier = case import_.alias {
        Some(glance.Named(alias)) -> Ok(alias)
        Some(glance.Discarded(_)) -> Error(Nil)
        None ->
          import_.module
          |> string.split("/")
          |> list.last
      }
      case qualifier {
        Ok(qualifier) -> dict.insert(imported, qualifier, import_.module)
        Error(Nil) -> imported
      }
    },
  )
}

/// Each unqualified value import, by the name it is used by, with its
/// module path and its name in that module.
fn unqualified_values(
  module: glance.Module,
) -> Dict(String, #(String, String)) {
  unqualified_imports(module, fn(import_) { import_.unqualified_values })
}

fn unqualified_imports(
  module: glance.Module,
  names: fn(glance.Import) -> List(glance.UnqualifiedImport),
) -> Dict(String, #(String, String)) {
  list.fold(module.imports, dict.new(), fn(found, definition) {
    let import_ = definition.definition
    list.fold(names(import_), found, fn(found, value) {
      let local = case value.alias {
        Some(alias) -> alias
        None -> value.name
      }
      dict.insert(found, local, #(import_.module, value.name))
    })
  })
}
