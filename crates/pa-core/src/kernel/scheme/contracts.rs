//! Call contracts: every kernel function refuses a call it does not declare,
//! before the function runs, with an error the model repairs from in one step.
//!
//! The dialect binds keyword arguments (`name:`) by counting them, as Steel did: a
//! call may pass any keyword as long as it passes no more than the function
//! declares, so a misspelt option (`timout-ms:`) binds nothing, the declared
//! one keeps its default, and the call runs as if the option were absent. It
//! also takes the first of a repeated keyword, and answers a keyword with no
//! value with an arity error that names neither.
//!
//! `KernelEngine::load` is how the kernel's Scheme sources (and skills'
//! sources) reach the engine: it runs the source, then reads the same text
//! as Steel's parser read it ([`super::reader`], [`contracts_of`]) and puts
//! each public `(define/kw (name ...) ...)` or `(define (name ...) ...)` behind a check built from its own
//! parameter list. The accepted keywords are therefore the ones the
//! definition binds; no second list exists to drift from it. A refused call
//! reaches neither the function's defaults nor its body:
//!
//! - an option the function does not declare (with the nearest declared one
//!   when the name is close), the same option twice, an option with no value;
//! - too few or too many arguments before the options;
//! - a symbol where an optional argument is given: the dialect's binding of
//!   optional arguments passes over every symbol, so `(rlm-collect 'worker)`
//!   collected every child.
//!
//! Exempt: a function with a rest parameter (`attach-image`, `api-help`,
//! and any skill function that reads its own rest list) takes whatever
//! follows its declared arguments; only its required arguments are counted.
//! Names starting with `%` are the kernel's own plumbing and are not wrapped,
//! and a function a cell defines for itself keeps the dialect's own binding.
//!
//! `bash` and the `fs-*` tools take keywords like every other function, and
//! for one release still take the options hash they took before in place of
//! them: an optional parameter bound as [`LEGACY_OPTIONS`], which counts as
//! an argument and is left out of the call form. The hash's keys are checked
//! in Rust against the table the tool reads them from, and an MCP tool's
//! arguments are checked against its schema; both word their refusal through
//! [`undeclared`], and all three are counted through [`Refusals`].

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write;
use std::sync::{Arc, LazyLock, Mutex, PoisonError};

use serde_json::json;

use crate::kernel::call_refusals::CallRefusal;
use crate::kernel::shared::{HostHandlerFn, HostRequestHandlers, HostRequestPayload};

use super::reader::{self, spelled, Datum, DatumKind, ReadAs, ReadError, SyntaxWord};

#[cfg(test)]
mod tests;

/// How a refused name is written back to the model.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Spelling {
    /// A keyword argument, written `name:` (the name, as the kernel holds
    /// it, carries a `#:`).
    Keyword,
    /// A key of an options hash, `'name`.
    HashKey,
    /// An argument of an MCP tool, `"name"`.
    ToolArgument,
}

/// A call refused for a name its function does not declare: the sentence,
/// without the function's name in front.
#[derive(Debug)]
pub(super) struct Undeclared(String);

impl std::fmt::Display for Undeclared {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for Undeclared {}

/// The refusal of `given`, which `function` does not declare: what it
/// accepts, and the accepted name nearest to `given` when one is close.
pub(super) fn undeclared(
    function: &str,
    spelling: Spelling,
    given: &str,
    accepted: &[&str],
) -> Undeclared {
    let (noun, written): (&str, fn(&str) -> String) = match spelling {
        Spelling::Keyword => ("option", spelled),
        Spelling::HashKey => ("option", |name| format!("'{name}")),
        Spelling::ToolArgument => ("argument", |name| format!("{name:?}")),
    };
    // Edit distance to each accepted name; the nearest is offered when it is
    // within a third of the longer name (and always within two edits).
    let nearest = accepted
        .iter()
        .map(|candidate| {
            let (from, to) = (given.as_bytes(), candidate.as_bytes());
            let mut row: Vec<usize> = (0..=to.len()).collect();
            for (at, letter) in from.iter().enumerate() {
                let mut diagonal = row[0];
                row[0] = at + 1;
                for (column, other) in to.iter().enumerate() {
                    let substituted = diagonal + usize::from(letter != other);
                    diagonal = row[column + 1];
                    row[column + 1] = substituted.min(diagonal + 1).min(row[column] + 1);
                }
            }
            (row[to.len()], *candidate)
        })
        .filter(|(distance, candidate)| *distance <= (given.len().max(candidate.len()) / 3).max(2))
        .min();
    let mut sentence = format!("unknown {noun} {}.", written(given));
    if let Some((_, candidate)) = nearest {
        let _ = write!(sentence, " Did you mean {}?", written(candidate));
    }
    if accepted.is_empty() {
        let _ = write!(sentence, " {function} takes no {noun}s");
    } else {
        let names: Vec<String> = accepted.iter().map(|name| written(name)).collect();
        let _ = write!(sentence, " {function} accepts {}", names.join(" "));
    }
    Undeclared(sentence)
}

/// Where a session's refused calls are counted: its `call.refused` host
/// request, sent without waiting for the reply.
#[derive(Clone)]
pub(super) struct Refusals {
    handler: Option<HostHandlerFn>,
    runtime: tokio::runtime::Handle,
}

impl Refusals {
    /// Count one refused call. Adoption telemetry: nothing waits for it, and
    /// a count the host refuses changes nothing here.
    pub(super) fn count(&self, refusal: CallRefusal) {
        if let Some(handler) = &self.handler {
            let counted = handler(HostRequestPayload {
                data: json!({ "type": "call.refused", "class": refusal.class() }),
            });
            self.runtime.spawn(async move {
                let _ = counted.await;
            });
        }
    }
}

impl Refusals {
    /// Refused calls counted through `handlers`' `call.refused` request.
    /// Must be called from within a tokio runtime.
    pub(super) fn new(handlers: &HostRequestHandlers) -> Self {
        Refusals {
            handler: handlers.get("call.refused").cloned(),
            runtime: tokio::runtime::Handle::current(),
        }
    }
}

/// One argument of a checked call as the check reads it: a symbol's name
/// (a keyword's carries its `#:`), or `None` for any other value.
pub(super) type Given<'a> = Option<&'a str>;

/// What one checked call declares and passes.
pub(super) struct Call<'a> {
    pub(super) function: &'a str,
    /// Each with its `#:`.
    pub(super) keywords: &'a [&'a str],
    pub(super) required: isize,
    pub(super) optional: isize,
    pub(super) variadic: bool,
    pub(super) usage: &'a str,
    pub(super) arguments: &'a [Given<'a>],
}

/// The refusal of `call` under the contract its function's definition
/// declares, with its class; `None` admits the call.
pub(super) fn refusal(call: &Call<'_>) -> Option<(CallRefusal, String)> {
    let Call {
        function,
        keywords,
        required,
        optional,
        variadic,
        usage,
        arguments,
    } = *call;
    let (mut positional, mut symbol) = (0_isize, None);
    let mut seen: Vec<&str> = Vec::new();
    let mut refusal = None;
    let mut given = arguments.iter().copied();
    while let (Some(named), None) = (given.next(), &refusal) {
        // A rest parameter takes whatever follows.
        let Some(option) = named.filter(|name| !variadic && name.starts_with("#:")) else {
            symbol = symbol.or(named);
            positional += 1;
            continue;
        };
        let value = given.next();
        let declared = keywords.contains(&option);
        refusal = if !declared {
            let mut sentence = undeclared(function, Spelling::Keyword, option, keywords).0;
            if keywords.is_empty() {
                // The tools that take a hash say how to pass this one.
                if usage.contains("[options]") {
                    let _ = write!(
                        sentence,
                        " as keywords: its options are one hash, (hash '{} value), \
                         passed as [options] in {usage}",
                        option.trim_start_matches("#:")
                    );
                } else {
                    let _ = write!(sentence, ": {usage}");
                }
            }
            Some((CallRefusal::UnknownOption, sentence))
        } else if seen.contains(&option) {
            Some((
                CallRefusal::RepeatedOption,
                format!("option {} is given twice: pass it once", spelled(option)),
            ))
        } else if value.is_none() {
            let option = spelled(option);
            Some((
                CallRefusal::OptionWithoutValue,
                format!("option {option} has no value: write {option} followed by its value"),
            ))
        } else {
            seen.push(option);
            None
        };
    }
    let most = required + optional;
    if refusal.is_none() && (positional < required || (!variadic && positional > most)) {
        let (expected, last) = if variadic {
            (format!("at least {required}"), required)
        } else if optional == 0 {
            (format!("{required}"), most)
        } else {
            (format!("{required} to {most}"), most)
        };
        refusal = Some((
            CallRefusal::Arity,
            format!(
                "expected {expected} argument{} before any options, got {positional}: {usage}",
                if last == 1 { "" } else { "s" }
            ),
        ));
    }
    // The dialect's binding of optional arguments passes over every symbol,
    // so the argument after one would silently get its default.
    if let (None, Some(symbol), true) = (&refusal, symbol, !variadic && positional > required) {
        refusal = Some((
            CallRefusal::Arity,
            format!(
                "the symbol '{symbol} cannot be passed in a call that gives an optional \
                 argument (it would be dropped): pass a string: {usage}"
            ),
        ));
    }
    refusal.map(|(class, sentence)| (class, format!("{function}: {sentence}")))
}

/// The binding of the optional parameter through which `bash` and the
/// `fs-*` tools take a deprecated options hash: counted, never written in
/// the call form.
const LEGACY_OPTIONS: &str = "legacy-options";

/// What one function's definition declares.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Contract {
    pub(super) function: String,
    /// Each with its `#:`.
    pub(super) keywords: Vec<String>,
    pub(super) required: isize,
    pub(super) optional: isize,
    pub(super) variadic: bool,
    /// The call form: `(name required [optional] keyword: . rest)`.
    pub(super) usage: String,
}

/// The most sources whose contracts are kept: the kernel's own, and room for
/// the skills' as they are edited.
const SOURCES_KEPT: usize = 512;

/// The contracts of the sources read so far, by their text: the kernel's own
/// sources are read once in the process, not once per session.
static DECLARED: LazyLock<Mutex<HashMap<String, Arc<Vec<Contract>>>>> =
    LazyLock::new(Mutex::default);

/// The contracts of the public functions `source` defines at the top level,
/// by name, the last definition of a name winning (it is the one the engine
/// holds).
///
/// A definition is `(define/kw (name parameter ...) body ...)`, or a form
/// Steel's parser reads as one: `(define (name parameter ...) body ...)` or
/// `(define name (lambda (parameter ...) body ...))`, in any spelling of
/// `define` and `lambda`, read as code ([`ReadAs::Code`]) and not wrapped
/// by a `;;@doc` comment. A keyword parameter is `name:` (or, for one
/// release, `#:name`). A form Steel could not lower (which the engine has
/// refused already) declares nothing.
fn declared(source: &str) -> Result<Vec<Contract>, ReadError> {
    let mut contracts: BTreeMap<String, Contract> = BTreeMap::new();
    for form in reader::read_code(source)?.forms {
        let DatumKind::List {
            items,
            tail: None,
            read_as: ReadAs::Code,
        } = &form.kind
        else {
            continue;
        };
        let (Some(head), Some(target)) = (items.first(), items.get(1)) else {
            continue;
        };
        if !names(head, &[SyntaxWord::Define], &["define", "define/kw"]) {
            continue;
        }
        let (name, parameters, rest) = match &target.kind {
            // `(define (name parameter ...) body ...)`: the parameters are
            // the outermost list's and the name is the innermost head, as
            // Steel reads a curried definition.
            DatumKind::List {
                items: signature,
                tail,
                ..
            } => {
                if items.len() < 3 {
                    continue;
                }
                let mut name = signature.first();
                while let Some(DatumKind::List { items: inner, .. }) = name.map(|name| &name.kind) {
                    if inner.first().and_then(Datum::symbol) == Some("datum->syntax") {
                        break;
                    }
                    name = inner.first();
                }
                let parameters: Vec<&Datum> =
                    signature.iter().skip(1).chain(tail.as_deref()).collect();
                (name, parameters, tail.is_some())
            }
            // `(define name (lambda (parameter ...) body ...))`.
            DatumKind::Symbol(_)
            | DatumKind::Syntax(_)
            | DatumKind::Keyword(_)
            | DatumKind::String(_)
            | DatumKind::Character(_)
            | DatumKind::Boolean(_)
            | DatumKind::Number(_) => {
                let [_, _, function] = items.as_slice() else {
                    continue;
                };
                let DatumKind::List {
                    items: lambda,
                    tail: None,
                    read_as: ReadAs::Code,
                } = &function.kind
                else {
                    continue;
                };
                if lambda.len() < 3
                    || !names(&lambda[0], &[SyntaxWord::Lambda], &["lambda", "fn", "λ"])
                {
                    continue;
                }
                match &lambda[1].kind {
                    DatumKind::List { items, tail, .. } => (
                        Some(target),
                        items.iter().chain(tail.as_deref()).collect(),
                        tail.is_some(),
                    ),
                    DatumKind::Symbol(_)
                    | DatumKind::Syntax(_)
                    | DatumKind::Keyword(_)
                    | DatumKind::String(_)
                    | DatumKind::Character(_)
                    | DatumKind::Boolean(_)
                    | DatumKind::Number(_) => (Some(target), vec![&lambda[1]], true),
                    DatumKind::Vector(_)
                    | DatumKind::Bytevector(_)
                    | DatumKind::Prefixed { .. } => {
                        continue;
                    }
                }
            }
            DatumKind::Vector(_) | DatumKind::Bytevector(_) | DatumKind::Prefixed { .. } => {
                continue;
            }
        };
        let Some(name) = name.and_then(Datum::symbol) else {
            continue;
        };
        if name.starts_with('%') {
            continue;
        }
        let mut contract = Contract {
            function: name.to_string(),
            keywords: Vec::new(),
            required: 0,
            optional: 0,
            variadic: false,
            usage: format!("({name}"),
        };
        let mut parameters = parameters.into_iter().peekable();
        while let Some(parameter) = parameters.next() {
            if let DatumKind::Keyword(keyword) = &parameter.kind {
                // The keyword's binding and default follow it.
                parameters.next();
                contract.keywords.push(keyword.clone());
                let _ = write!(contract.usage, " {}", spelled(keyword));
            } else if rest && parameters.peek().is_none() {
                contract.variadic = true;
                let _ = write!(contract.usage, " . {parameter}");
            } else if let (true, DatumKind::List { items, .. }) =
                (parameter.stays_list(), &parameter.kind)
            {
                // `[name default]`.
                contract.optional += 1;
                let _ = match items.first() {
                    Some(binding) if binding.to_string() == LEGACY_OPTIONS => Ok(()),
                    Some(binding) => write!(contract.usage, " [{binding}]"),
                    None => write!(contract.usage, " []"),
                };
            } else {
                contract.required += 1;
                let _ = write!(contract.usage, " {parameter}");
            }
        }
        contract.usage.push(')');
        contracts.insert(name.to_string(), contract);
    }
    Ok(contracts.into_values().collect())
}

/// Whether `datum` is a word Steel reads as one of `syntax`, or an
/// identifier spelled as one of `spellings`, which Steel lowers the same.
fn names(datum: &Datum, syntax: &[SyntaxWord], spellings: &[&str]) -> bool {
    match &datum.kind {
        DatumKind::Syntax(word) => syntax.contains(word),
        DatumKind::Symbol(name) => spellings.contains(&name.as_str()),
        DatumKind::Keyword(_)
        | DatumKind::String(_)
        | DatumKind::Character(_)
        | DatumKind::Boolean(_)
        | DatumKind::Number(_)
        | DatumKind::List { .. }
        | DatumKind::Vector(_)
        | DatumKind::Bytevector(_)
        | DatumKind::Prefixed { .. } => false,
    }
}

/// The contracts of the public functions `source` defines at the top
/// level ([`declared`]), read once per source text in the process.
///
/// # Errors
///
/// The source does not read: the reader's error with its line and column.
pub(super) fn contracts_of(source: &str) -> Result<Arc<Vec<Contract>>, String> {
    let known = DECLARED
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get(source)
        .cloned();
    if let Some(known) = known {
        return Ok(known);
    }
    let contracts = Arc::new(declared(source).map_err(|error| {
        let (line, column) = error.span.line_column(source);
        format!("{error} (line {line}, column {column})")
    })?);
    let mut declared = DECLARED.lock().unwrap_or_else(PoisonError::into_inner);
    if declared.len() < SOURCES_KEPT {
        declared.insert(source.to_string(), Arc::clone(&contracts));
    }
    Ok(contracts)
}
