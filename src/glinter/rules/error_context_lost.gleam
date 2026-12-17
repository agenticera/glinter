import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glinter/rule

/// The names gleam/result's map_error and replace_error can be called by in
/// this module: module qualifiers (`result`, or an import alias) and
/// unqualified names. With `signatures`, replace_error is checked too, and
/// `bound` holds the names bound so far in the current function. With
/// `drops`, the other ways to discard an error are checked too, and a name
/// bound without an annotation is known by the value it is bound to, and
/// `outer` holds the names bound outside each anonymous function and block
/// being visited, so that its names go out of scope after it.
type Context {
  Context(
    qualifiers: List(String),
    unqualified: List(String),
    unqualified_replace_error: List(String),
    signatures: Option(Signatures),
    drops: Bool,
    bound: Dict(String, Binding),
    outer: List(Dict(String, Binding)),
  )
}

/// What is known about a name bound in the current function.
type Binding {
  /// Bound once, with this annotation.
  Typed(glance.Type)
  /// Bound once, without an annotation, to a Result with this error type.
  Holds(ErrorType)
  /// Bound more than once, or bound by a pattern.
  Untyped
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

/// What the rule reads from a module: the return annotation and the
/// parameters of each function, its parameterless type aliases, and its
/// imports, which name the modules of the types those mention.
type Interface {
  Interface(
    functions: Dict(String, glance.Type),
    parameters: Dict(String, List(glance.FunctionParameter)),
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
  schema(name: name, signatures: None, drops: False)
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
  with_signatures(name: name, modules: modules, drops: False)
}

/// Build the rule as `named_with_replace_error` does, and also report the
/// other ways to discard an error that is known not to be Nil:
///
/// - a `case` arm whose pattern for a Result subject is `Error(_)` or
///   `Error(..)`, or `_` when no arm of the case matches `Error`;
/// - `result.is_ok`, `result.is_error`, `result.unwrap`,
///   `result.lazy_unwrap` and `option.from_result` on such a Result, and
///   `list.filter_map` and `list.find_map` with a function that returns
///   one;
/// - an anonymous function whose parameter is discarded (`fn(_) { .. }`,
///   or `use _ <- ..`), passed to a function that calls it with the error
///   of a Result argument of the same call: the parameter's type is a type
///   variable that is also the error type of a Result parameter. The
///   function must be known, as for `replace_error`. `result.map_error` is
///   left to the check above, which reports it whatever the error type.
///
/// The error type is known as for `replace_error`. A name bound without an
/// annotation is also known by the value it is bound to, and an anonymous
/// function by its return annotation or else its last expression. A finding
/// is reported at the `Error(_)` or `_` pattern, at the name of the called
/// function, or at the anonymous function or the `use` pattern.
pub fn named_with_dropped_errors(
  name name: String,
  modules modules: Dict(String, glance.Module),
) -> rule.Rule {
  with_signatures(name: name, modules: modules, drops: True)
}

fn with_signatures(
  name name: String,
  modules modules: Dict(String, glance.Module),
  drops drops: Bool,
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
        schema: schema(name: name, signatures: Some(signatures), drops: drops),
        source: source,
      ).0
    },
  )
}

fn schema(
  name name: String,
  signatures signatures: Option(Signatures),
  drops drops: Bool,
) -> rule.ModuleRuleSchema(Context) {
  let schema =
    rule.new_with_context(
      name: name,
      initial: Context(
        qualifiers: ["result"],
        unqualified: [],
        unqualified_replace_error: [],
        signatures: signatures,
        drops: drops,
        bound: dict.new(),
        outer: [],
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
    Some(signatures) ->
      schema
      |> rule.with_function_visitor(visitor: fn(definition, _span, context) {
        #([], Context(..context, bound: parameters(definition.definition)))
      })
      |> rule.with_statement_visitor(visitor: fn(statement, context) {
        let errors = case context.drops {
          True -> check_use(statement, signatures, context.bound)
          False -> []
        }
        #(errors, bind_statement(statement, context))
      })
      |> rule.with_expression_enter_visitor(
        visitor: fn(expression, span, context) {
          let errors = case context.drops {
            True ->
              list.append(
                check_expression(expression, span, context),
                check_drops(expression, signatures, context.bound),
              )
            False -> check_expression(expression, span, context)
          }
          let context = case context.drops, expression {
            True, glance.Fn(..) | True, glance.Block(..) ->
              Context(..context, outer: [context.bound, ..context.outer])
            _, _ -> context
          }
          #(errors, bind_expression(expression, context))
        },
      )
      |> rule.with_expression_exit_visitor(
        visitor: fn(expression, _span, context) {
          case expression, context.outer {
            glance.Fn(..), [bound, ..outer]
            | glance.Block(..), [bound, ..outer]
              if context.drops
            -> #([], Context(..context, bound: bound, outer: outer))
            _, _ -> #([], context)
          }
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

// --- Other ways to discard an error ------------------------------------------

/// A function that discards the error of one of its arguments: its module
/// path and name, the labels of its parameters, the position of that
/// argument, and whether that argument is a function that returns the
/// Result, rather than the Result itself.
type Discarding {
  Discarding(
    module: String,
    name: String,
    labels: List(Option(String)),
    position: Int,
    returned: Bool,
  )
}

const discarding = [
  Discarding("gleam/result", "is_ok", [None], 0, False),
  Discarding("gleam/result", "is_error", [None], 0, False),
  Discarding("gleam/result", "unwrap", [None, Some("or")], 0, False),
  Discarding("gleam/result", "lazy_unwrap", [None, Some("or")], 0, False),
  Discarding("gleam/option", "from_result", [None], 0, False),
  Discarding("gleam/list", "filter_map", [None, Some("with")], 1, True),
  Discarding("gleam/list", "find_map", [Some("in"), Some("with")], 1, True),
]

/// An argument of a call. `piped` marks the value that a pipe gives.
type Argument {
  Argument(label: Option(String), value: Value, piped: Bool)
}

type Value {
  Given(glance.Expression)
  /// The hole of a capture that no pipe fills.
  Hole
  /// The function that `use` passes, with its patterns.
  UseCallback(patterns: List(glance.UsePattern))
}

fn check_drops(
  expression: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  case expression {
    glance.Case(_, subjects, clauses) ->
      check_case(subjects, clauses, signatures, bound)
    glance.Call(_, function, fields) ->
      check_arguments(function, from_fields(fields), False, signatures, bound)
    glance.FnCapture(_, label, function, before, after) ->
      check_arguments(
        function,
        capture_arguments(label, before, after, Hole),
        False,
        signatures,
        bound,
      )
    // A call that a pipe gives its first argument has one argument too few
    // on its own, so only the pipe checks it. A capture is checked on its
    // own too, so the pipe checks only what depends on the piped value.
    glance.BinaryOperator(_, glance.Pipe, input, target) -> {
      let piped = Argument(None, Given(input), True)
      case target {
        glance.Call(_, function, fields) ->
          check_arguments(
            function,
            [piped, ..from_fields(fields)],
            False,
            signatures,
            bound,
          )
        glance.FnCapture(_, label, function, before, after) ->
          check_arguments(
            function,
            capture_arguments(label, before, after, Given(input)),
            True,
            signatures,
            bound,
          )
        glance.FieldAccess(..) | glance.Variable(..) ->
          check_arguments(target, [piped], False, signatures, bound)
        _ -> []
      }
    }
    _ -> []
  }
}

/// `use _ <- f(..)`: the callback is the last argument.
fn check_use(
  statement: glance.Statement,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  case statement {
    glance.Use(_, patterns, function) -> {
      let #(function, arguments) = case function {
        glance.Call(_, function, fields) -> #(function, from_fields(fields))
        function -> #(function, [])
      }
      let callback = Argument(None, UseCallback(patterns), False)
      check_callbacks(
        function,
        list.append(arguments, [callback]),
        False,
        signatures,
        bound,
      )
    }
    _ -> []
  }
}

fn from_fields(
  fields: List(glance.Field(glance.Expression)),
) -> List(Argument) {
  list.map(fields, fn(field) {
    case field {
      glance.LabelledField(label, _, item) ->
        Argument(Some(label), Given(item), False)
      glance.ShorthandField(label, location) ->
        Argument(Some(label), Given(glance.Variable(location, label)), False)
      glance.UnlabelledField(item) -> Argument(None, Given(item), False)
    }
  })
}

fn capture_arguments(
  label: Option(String),
  before: List(glance.Field(glance.Expression)),
  after: List(glance.Field(glance.Expression)),
  hole: Value,
) -> List(Argument) {
  let piped = case hole {
    Given(_) -> True
    Hole | UseCallback(_) -> False
  }
  list.flatten([
    from_fields(before),
    [Argument(label, hole, piped)],
    from_fields(after),
  ])
}

/// The argument for each parameter, given the parameters' labels: a
/// labelled argument goes to the parameter with its label, and the others
/// fill the remaining parameters in order. Arguments that do not fit, such
/// as a call that a pipe completes, give an error.
fn assign(
  labels: List(Option(String)),
  arguments: List(Argument),
) -> Result(List(Argument), Nil) {
  case list.length(arguments) == list.length(labels) {
    True -> {
      let #(labelled, positional) =
        list.partition(arguments, fn(argument) {
          option.is_some(argument.label)
        })
      assign_loop(labels, labelled, positional, [])
    }
    False -> Error(Nil)
  }
}

fn assign_loop(
  labels: List(Option(String)),
  labelled: List(Argument),
  positional: List(Argument),
  assigned: List(Argument),
) -> Result(List(Argument), Nil) {
  case labels {
    [] -> Ok(list.reverse(assigned))
    [label, ..labels] -> {
      let by_label = case label {
        Some(_) -> list.find(labelled, fn(argument) { argument.label == label })
        None -> Error(Nil)
      }
      case by_label, positional {
        Ok(argument), _ ->
          assign_loop(labels, labelled, positional, [argument, ..assigned])
        Error(Nil), [argument, ..positional] ->
          assign_loop(labels, labelled, positional, [argument, ..assigned])
        Error(Nil), [] -> Error(Nil)
      }
    }
  }
}

fn at(items: List(a), position: Int) -> Result(a, Nil) {
  items |> list.drop(position) |> list.first
}

/// A call of a function that discards an error, or that passes an error to
/// a callback that discards it. With `only_piped`, only a Result that the
/// pipe gives is checked.
fn check_arguments(
  function: glance.Expression,
  arguments: List(Argument),
  only_piped: Bool,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  list.append(
    check_discarding(function, arguments, only_piped, signatures, bound),
    check_callbacks(function, arguments, only_piped, signatures, bound),
  )
}

fn check_discarding(
  function: glance.Expression,
  arguments: List(Argument),
  only_piped: Bool,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  let found = case target(function, signatures, bound) {
    Ok(#(Some(path), name)) ->
      list.find(discarding, fn(known) {
        known.module == path && known.name == name
      })
    _ -> Error(Nil)
  }
  let argument = case found {
    Ok(known) ->
      case assign(known.labels, arguments) {
        Ok(assigned) ->
          case at(assigned, known.position) {
            Ok(Argument(value: Given(item), piped:, ..))
              if !only_piped || piped
            -> Ok(#(item, known.returned))
            _ -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
  let error = case argument {
    Ok(#(item, True)) -> function_error(item, signatures, bound, 0)
    Ok(#(item, False)) -> error_type(item, signatures, bound, 0)
    Error(Nil) -> UnknownError
  }
  case error {
    InformativeError(source) -> [
      rule.error(
        message: display(function)
          <> " discards the error "
          <> source
          <> ": consider keeping it instead",
        details: "Discarding the original error loses context for debugging and error handling.",
        location: function.location,
      ),
    ]
    NilError | UnknownError -> []
  }
}

/// A callback whose parameter is discarded, passed for a parameter of type
/// `fn(.., e, ..) -> ..`, where the type variable `e` is the error type of
/// a Result parameter of the same function.
fn check_callbacks(
  function: glance.Expression,
  arguments: List(Argument),
  only_piped: Bool,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  let by_use =
    list.any(arguments, fn(argument) {
      case argument.value {
        UseCallback(_) -> True
        Given(_) | Hole -> False
      }
    })
  let found = case callee(function, signatures, bound) {
    // map_error with fn(_) is reported whatever the error type, by
    // check_call.
    Ok(#(Some("gleam/result"), "map_error", _, _)) if !by_use -> []
    Ok(#(_, _, parameters, interface)) ->
      case assign(list.map(parameters, fn(p) { p.label }), arguments) {
        Ok(assigned) -> {
          let pairs = list.zip(parameters, assigned)
          list.flat_map(pairs, fn(pair) {
            case pair {
              #(
                glance.FunctionParameter(
                  type_: Some(glance.FunctionType(_, inputs, _)),
                  ..,
                ),
                Argument(value:, ..),
              ) ->
                discarded_inputs(value)
                |> list.filter_map(fn(discarded) {
                  let #(position, location) = discarded
                  case at(inputs, position) {
                    Ok(glance.VariableType(_, variable)) ->
                      list.find_map(pairs, fn(other) {
                        let #(parameter, argument) = other
                        case
                          error_variable(parameter.type_, interface)
                          == Ok(variable),
                          argument
                        {
                          True, Argument(value: Given(item), piped:, ..)
                            if !only_piped || piped
                          ->
                            case error_type(item, signatures, bound, 0) {
                              InformativeError(source) ->
                                Ok(rule.error(
                                  message: "A discarded callback parameter drops the error "
                                    <> source
                                    <> ", which "
                                    <> display(function)
                                    <> " passes to it: consider keeping it instead",
                                  details: "Discarding the original error loses context for debugging and error handling.",
                                  location: location,
                                ))
                              NilError | UnknownError -> Error(Nil)
                            }
                          _, _ -> Error(Nil)
                        }
                      })
                    _ -> Error(Nil)
                  }
                })
              _ -> []
            }
          })
        }
        Error(Nil) -> []
      }
    Error(Nil) -> []
  }
  // A callback that discards several parameters is one construct, reported
  // once at its location.
  list.fold(found, [], fn(kept, error) {
    case
      list.any(kept, fn(other) {
        rule.error_location(other) == rule.error_location(error)
      })
    {
      True -> kept
      False -> [error, ..kept]
    }
  })
  |> list.reverse
}

/// The positions of the discarded parameters of an anonymous function or a
/// `use` callback, with where to report each.
fn discarded_inputs(value: Value) -> List(#(Int, glance.Span)) {
  case value {
    Given(glance.Fn(location, arguments, _, _)) ->
      arguments
      |> list.index_map(fn(argument, position) { #(argument.name, position) })
      |> list.filter_map(fn(entry) {
        case entry {
          #(glance.Discarded(_), position) -> Ok(#(position, location))
          #(glance.Named(_), _) -> Error(Nil)
        }
      })
    UseCallback(patterns) ->
      patterns
      |> list.index_map(fn(pattern, position) { #(pattern.pattern, position) })
      |> list.filter_map(fn(entry) {
        case entry {
          #(glance.PatternDiscard(location, _), position) ->
            Ok(#(position, location))
          _ -> Error(Nil)
        }
      })
    Given(_) | Hole -> []
  }
}

/// The type variable that is the error type of a parameter of type
/// `Result(a, e)`.
fn error_variable(
  type_: Option(glance.Type),
  interface: Interface,
) -> Result(String, Nil) {
  case type_ {
    Some(glance.NamedType(
      _,
      "Result",
      module,
      [_, glance.VariableType(_, variable)],
    )) ->
      case type_origin(module, "Result", interface) {
        Ok(#("gleam", "Result")) -> Ok(variable)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The module path, the name, the parameters and the module interface of
/// the function a call names, when its module is known.
fn callee(
  function: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> Result(
  #(Option(String), String, List(glance.FunctionParameter), Interface),
  Nil,
) {
  let interface = case target(function, signatures, bound) {
    Ok(#(Some(path), name)) ->
      case dict.get(signatures.modules, path) {
        Ok(interface) -> Ok(#(Some(path), name, interface))
        Error(Nil) -> Error(Nil)
      }
    Ok(#(None, name)) -> Ok(#(None, name, signatures.local))
    Error(Nil) -> Error(Nil)
  }
  case interface {
    Ok(#(path, name, interface)) ->
      case dict.get(interface.parameters, name) {
        Ok(parameters) -> Ok(#(path, name, parameters, interface))
        Error(Nil) -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// A `case` arm that matches a Result subject with `Error(_)` or
/// `Error(..)`, or with `_`
/// when no arm of the case matches `Error` there. An arm whose value is the
/// subject variable itself passes the error on, and is not reported.
fn check_case(
  subjects: List(glance.Expression),
  clauses: List(glance.Clause),
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> List(rule.RuleError) {
  subjects
  |> list.index_map(fn(subject, position) {
    #(position, error_type(subject, signatures, bound, 0))
  })
  |> list.flat_map(fn(entry) {
    case entry {
      #(position, InformativeError(source)) -> {
        let subject = case at(subjects, position) {
          Ok(glance.Variable(_, name)) -> Some(name)
          _ -> None
        }
        let arms =
          list.flat_map(clauses, fn(clause) {
            list.filter_map(clause.patterns, at(_, position))
            |> list.map(fn(pattern) { #(pattern, clause.body) })
          })
        let matches_error = list.any(arms, fn(arm) { is_error_pattern(arm.0) })
        arms
        |> list.filter(fn(arm) {
          case arm.1, subject {
            glance.Variable(_, name), Some(subject) -> name != subject
            _, _ -> True
          }
        })
        |> list.map(fn(arm) { arm.0 })
        |> list.filter_map(fn(pattern) {
          case pattern {
            glance.PatternVariant(
              location,
              _,
              "Error",
              [glance.UnlabelledField(glance.PatternDiscard(..))],
              _,
            ) -> Ok(arm_finding("Error(_)", source, location))
            glance.PatternVariant(location, _, "Error", [], True) ->
              Ok(arm_finding("Error(..)", source, location))
            glance.PatternDiscard(location, _) if !matches_error ->
              Ok(arm_finding("The pattern _", source, location))
            _ -> Error(Nil)
          }
        })
      }
      _ -> []
    }
  })
}

/// `Error(..)`, also when bound to a name with `as`.
fn is_error_pattern(pattern: glance.Pattern) -> Bool {
  case pattern {
    glance.PatternVariant(_, _, "Error", _, _) -> True
    glance.PatternAssignment(_, inner, _) -> is_error_pattern(inner)
    _ -> False
  }
}

fn arm_finding(
  pattern: String,
  source: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: pattern
      <> " discards the error "
      <> source
      <> ": consider keeping it instead",
    details: "Discarding the original error loses context for debugging and error handling.",
    location: location,
  )
}

// --- Names bound in the current function -------------------------------------

/// A name bound in the current function hides a module function or an
/// import of the same name, so a call on it is not looked up. A name bound
/// more than once has no single type.
fn bind(
  bound: Dict(String, Binding),
  name: String,
  binding: Binding,
) -> Dict(String, Binding) {
  case dict.has_key(bound, name) {
    True -> dict.insert(bound, name, Untyped)
    False -> dict.insert(bound, name, binding)
  }
}

fn annotated_binding(annotation: Option(glance.Type)) -> Binding {
  case annotation {
    Some(annotation) -> Typed(annotation)
    None -> Untyped
  }
}

fn parameters(function: glance.Function) -> Dict(String, Binding) {
  list.fold(function.parameters, dict.new(), fn(bound, parameter) {
    case parameter.name {
      glance.Named(name) ->
        bind(bound, name, annotated_binding(parameter.type_))
      glance.Discarded(_) -> bound
    }
  })
}

fn bind_statement(statement: glance.Statement, context: Context) -> Context {
  let infer = case context.drops {
    True -> context.signatures
    False -> None
  }
  Context(..context, bound: bind_in(context.bound, statement, infer))
}

/// Bind the names a statement binds. With `infer`, a name bound without an
/// annotation is known by the error type of its value.
fn bind_in(
  bound: Dict(String, Binding),
  statement: glance.Statement,
  infer: Option(Signatures),
) -> Dict(String, Binding) {
  case statement {
    glance.Assignment(
      pattern: glance.PatternVariable(_, name),
      annotation: Some(annotation),
      ..,
    ) -> bind(bound, name, Typed(annotation))
    glance.Assignment(
      pattern: glance.PatternVariable(_, name),
      annotation: None,
      value:,
      ..,
    ) ->
      case infer {
        Some(signatures) ->
          bind(bound, name, Holds(error_type(value, signatures, bound, 0)))
        None -> bind(bound, name, Untyped)
      }
    glance.Assignment(pattern:, ..) -> bind_pattern(bound, pattern)
    glance.Use(patterns:, ..) ->
      list.fold(patterns, bound, fn(bound, use_pattern) {
        case use_pattern.pattern {
          glance.PatternVariable(_, name) ->
            bind(bound, name, annotated_binding(use_pattern.annotation))
          pattern -> bind_pattern(bound, pattern)
        }
      })
    _ -> bound
  }
}

fn bind_arguments(
  bound: Dict(String, Binding),
  arguments: List(glance.FnParameter),
) -> Dict(String, Binding) {
  list.fold(arguments, bound, fn(bound, argument) {
    case argument.name {
      glance.Named(name) -> bind(bound, name, annotated_binding(argument.type_))
      glance.Discarded(_) -> bound
    }
  })
}

fn bind_expression(expression: glance.Expression, context: Context) -> Context {
  case context.signatures, expression {
    Some(_), glance.Fn(_, arguments, _, _) ->
      Context(..context, bound: bind_arguments(context.bound, arguments))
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
  bound: Dict(String, Binding),
  pattern: glance.Pattern,
) -> Dict(String, Binding) {
  case pattern {
    glance.PatternVariable(_, name) -> bind(bound, name, Untyped)
    glance.PatternAssignment(_, inner, name) ->
      bind_pattern(bind(bound, name, Untyped), inner)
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
        Some(glance.Named(name)) -> bind(bound, name, Untyped)
        _ -> bound
      }
      case rest_name {
        glance.Named(name) -> bind(bound, name, Untyped)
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
          glance.ShorthandField(label, _) -> bind(bound, label, Untyped)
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
  bound: Dict(String, Binding),
  depth: Int,
) -> ErrorType {
  case depth > max_depth, expression {
    True, _ -> UnknownError
    False, glance.Variable(_, name) ->
      case dict.get(bound, name) {
        Ok(Typed(annotation)) ->
          annotated_error(
            annotation,
            signatures.local,
            "in " <> name,
            signatures,
          )
        Ok(Holds(known)) -> known
        Ok(Untyped) | Error(Nil) -> UnknownError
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

/// The error type of the Result that a function returns: an anonymous
/// function's return annotation, or else its last expression; or the return
/// annotation of a named or captured function.
fn function_error(
  item: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Binding),
  depth: Int,
) -> ErrorType {
  case item {
    glance.Fn(_, _, Some(return), _) ->
      annotated_error(
        return,
        signatures.local,
        "that the anonymous function returns",
        signatures,
      )
    glance.Fn(_, arguments, None, body) -> {
      let bound = bind_arguments(bound, arguments)
      let uses_use =
        list.any(body, fn(statement) {
          case statement {
            glance.Use(..) -> True
            _ -> False
          }
        })
      case uses_use, list.reverse(body) {
        False, [glance.Expression(last), ..earlier] -> {
          let bound =
            list.fold(list.reverse(earlier), bound, fn(bound, statement) {
              bind_in(bound, statement, Some(signatures))
            })
          error_type(last, signatures, bound, depth + 1)
        }
        _, _ -> UnknownError
      }
    }
    glance.FnCapture(_, _, function, _, _) ->
      returned_error(function, signatures, bound)
    glance.Variable(..) | glance.FieldAccess(..) ->
      returned_error(item, signatures, bound)
    _ -> UnknownError
  }
}

fn returned_error(
  function: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> ErrorType {
  case resolve(function, signatures, bound) {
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
  bound: Dict(String, Binding),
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
  bound: Dict(String, Binding),
) -> Resolved {
  case target(function, signatures, bound) {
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

/// The module path (None for the checked module) and the name of the
/// function that `function` names. A name bound in the current function
/// names no module function.
fn target(
  function: glance.Expression,
  signatures: Signatures,
  bound: Dict(String, Binding),
) -> Result(#(Option(String), String), Nil) {
  case function {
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

/// The interface of a module: the return annotations and the parameters of
/// its functions (only public ones when `public_only`), its parameterless
/// type aliases, and its imports.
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
    parameters: list.fold(
      module.functions,
      dict.new(),
      fn(parameters, definition) {
        let function = definition.definition
        case !public_only || function.publicity == glance.Public {
          True -> dict.insert(parameters, function.name, function.parameters)
          False -> parameters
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
