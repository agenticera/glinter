//// Apply `// nolint:` comments to the results of one file.
////
//// A comment suppresses a result when it names the result's rule and
//// targets the result's line (or, above a function, any line of that
//// function). Every result of a file, from module rules, project rules or
//// cross-file checks, goes through `apply` once, so one comment can be
//// checked against all of them.

import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import glinter/annotation.{type Annotation}
import glinter/rule.{type LintResult, LintResult}
import glinter/source

/// How `// nolint:` comments are checked.
pub type Suppressions {
  /// glinter's own behaviour. A comment with no rule is ignored and no
  /// reason is required. A comment that suppresses nothing gives a
  /// `nolint_unused` warning, and a comment after code on the same line
  /// gives a `nolint_inline` warning and suppresses nothing.
  Lenient
  /// Every comment must name at least one known rule and give a reason
  /// after `--`. A comment that breaks a requirement suppresses nothing
  /// and gives one finding named `invalid_name`. A valid comment that
  /// suppresses nothing gives one finding named `unused_name`. Both are
  /// errors unless a policy sets another severity.
  ///
  /// - `banned_reasons`: plain texts, not patterns. A reason that contains
  ///   one of them, in any letter case, is invalid. Empty texts are ignored.
  /// - `never_suppressible`: rule names that no comment may name.
  Strict(
    banned_reasons: List(String),
    never_suppressible: List(String),
    invalid_name: String,
    unused_name: String,
  )
}

/// Apply the comments in `source_text` to `results`, which all belong to
/// `file`. Returns the results that no comment suppresses, followed by the
/// findings about the comments themselves. `known_rules` are the names a
/// comment may name in strict mode.
pub fn apply(
  results results: List(LintResult),
  file file: String,
  source_text source_text: String,
  module module: glance.Module,
  suppressions suppressions: Suppressions,
  known_rules known_rules: List(String),
) -> List(LintResult) {
  let annotations = case suppressions {
    Lenient -> annotation.parse(source_text)
    Strict(..) -> annotation.parse_all(source_text)
  }
  let checked =
    list.map(annotations, fn(ann) {
      #(ann, problems(ann, suppressions, known_rules))
    })
  let usable =
    list.filter_map(checked, fn(entry) {
      case entry {
        #(ann, []) if !ann.inline -> Ok(ann)
        _ -> Error(Nil)
      }
    })
  let function_ranges = function_ranges(source_text, module)

  let #(kept, used) =
    list.fold(results, #([], []), fn(acc, result) {
      let #(kept, used) = acc
      let line = source.byte_offset_to_line(source_text, result.location.start)
      case list.find(usable, suppresses(_, result, line, function_ranges)) {
        Ok(ann) -> #(kept, [ann.comment_line, ..used])
        Error(Nil) -> #([result, ..kept], used)
      }
    })

  let comment_findings =
    list.flat_map(checked, fn(entry) {
      let #(ann, ann_problems) = entry
      comment_findings(
        ann,
        ann_problems,
        list.contains(used, ann.comment_line),
        file,
        source_text,
        suppressions,
      )
    })

  list.append(list.reverse(kept), comment_findings)
}

/// What is wrong with a comment in strict mode. Lenient mode accepts every
/// comment that `annotation.parse` returns.
fn problems(
  ann: Annotation,
  suppressions: Suppressions,
  known_rules: List(String),
) -> List(String) {
  case suppressions {
    Lenient -> []
    Strict(banned_reasons:, never_suppressible:, ..) -> {
      let no_rule = case ann.rules {
        [] -> ["it names no rule"]
        _ -> []
      }
      let reason = case ann.reason {
        None -> ["it gives no reason after --"]
        Some(text) ->
          case string.trim(text) {
            "" -> ["it gives no reason after --"]
            text -> {
              let lower = string.lowercase(text)
              list.filter_map(banned_reasons, fn(banned) {
                case
                  banned != ""
                  && string.contains(lower, string.lowercase(banned))
                {
                  True -> Ok("its reason contains \"" <> banned <> "\"")
                  False -> Error(Nil)
                }
              })
            }
          }
      }
      let unknown =
        ann.rules
        |> list.filter(fn(name) { !list.contains(known_rules, name) })
        |> list.map(fn(name) { "it names an unknown rule: " <> name })
      let unsuppressible =
        ann.rules
        |> list.filter(list.contains(never_suppressible, _))
        |> list.map(fn(name) {
          "it names a rule that cannot be suppressed: " <> name
        })
      let inline = case ann.inline {
        True -> ["it follows code on the same line"]
        False -> []
      }
      list.flatten([no_rule, reason, unknown, unsuppressible, inline])
    }
  }
}

fn suppresses(
  ann: Annotation,
  result: LintResult,
  line: Int,
  function_ranges: List(#(Int, Int)),
) -> Bool {
  list.contains(ann.rules, result.rule)
  && case ann.scope {
    annotation.LineScope -> ann.target_line == line
    annotation.FunctionScope ->
      list.any(function_ranges, fn(range) {
        let #(start, end) = range
        start == ann.target_line && line >= start && line <= end
      })
    annotation.Stale -> False
  }
}

fn comment_findings(
  ann: Annotation,
  ann_problems: List(String),
  used: Bool,
  file: String,
  source_text: String,
  suppressions: Suppressions,
) -> List(LintResult) {
  let offset = source.line_to_byte_offset(source_text, ann.comment_line)
  let finding = fn(rule_name, severity, message, details) {
    LintResult(
      rule: rule_name,
      severity: severity,
      file: file,
      location: glance.Span(start: offset, end: offset),
      message: message,
      details: details,
    )
  }
  let rules_text = string.join(ann.rules, ", ")
  case suppressions, ann_problems {
    Lenient, _ ->
      case ann.inline, ann.scope, used {
        True, _, _ -> [
          finding(
            "nolint_inline",
            rule.Warning,
            "Trailing inline nolint is disallowed: move it to its own line above the target",
            "// nolint comments must precede the line they suppress, e.g.\n    // nolint: avoid_panic\n    panic as \"x\"\nTrailing inline placement (`code // nolint:`) is fragile because `gleam format` may move the comment off the line when wrapping, silently breaking the suppression.",
          ),
        ]
        False, annotation.Stale, _ -> [
          finding(
            "nolint_unused",
            rule.Warning,
            "Stale nolint annotation is not followed by code",
            "This // nolint: comment is followed by a blank line or end of file. Move it directly above the code it should suppress.",
          ),
        ]
        False, _, False -> [
          finding(
            "nolint_unused",
            rule.Warning,
            "Unused nolint annotation: no "
              <> rules_text
              <> " warnings were suppressed",
            "This // nolint: comment didn't suppress any warnings. Remove it if the code has been fixed, or check the rule names for typos.",
          ),
        ]
        False, _, True -> []
      }
    Strict(invalid_name:, ..), [_, ..] -> [
      finding(
        invalid_name,
        rule.Error,
        "Invalid nolint comment: " <> string.join(ann_problems, "; "),
        "Write `// nolint: <rule> -- <reason>` on its own line directly above the code. Name each rule it suppresses and say why the finding does not apply there. An invalid comment suppresses nothing.",
      ),
    ]
    Strict(unused_name:, ..), [] ->
      case used {
        True -> []
        False -> [
          finding(
            unused_name,
            rule.Error,
            "Unused nolint comment: no "
              <> rules_text
              <> " finding was suppressed",
            "Remove the comment if the code has been fixed. Otherwise check the rule names, and put the comment directly above the code it suppresses.",
          ),
        ]
      }
  }
}

fn function_ranges(
  source_text: String,
  module: glance.Module,
) -> List(#(Int, Int)) {
  list.map(module.functions, fn(func_def) {
    let span = func_def.definition.location
    #(
      source.byte_offset_to_line(source_text, span.start),
      source.byte_offset_to_line(source_text, span.end),
    )
  })
}
