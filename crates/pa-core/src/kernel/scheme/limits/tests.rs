//! Runaway cells against a real session kernel: each fails as its own cell,
//! and a second session's kernel in the same process keeps answering.

use crate::kernel::scheme::SchemeKernelProvisioner;
use crate::kernel::shared::{host_handler, HostRequestHandlers, HostRequestPayload};
use crate::tools::kernel_cell::{KernelExecuteOptions, KernelProvisioner as _};

/// What `code` did as one cell: its value's text, or the start of its error.
async fn cell(provisioner: &SchemeKernelProvisioner, code: &str) -> Result<String, String> {
    let result = provisioner
        .ensure(None, None)
        .await
        .unwrap()
        .execute(
            code,
            KernelExecuteOptions {
                signal: None,
                timeout_ms: None,
                on_stream: None,
                on_late_sent_agent_message: None,
                tool_call_id: None,
            },
        )
        .await
        .unwrap();
    match result.error {
        None => Ok(result.result.unwrap_or_default()),
        Some(error) => Err(error
            .evalue
            .trim_start_matches("Error: Generic: ")
            .chars()
            .take(40)
            .collect()),
    }
}

/// Every shape that ran a 2 MiB thread off its stack (and so ended the whole
/// process) when it was measured: source nested 172 deep, a value nested
/// 1,400 deep on its way to JSON, 2,800 deep in the reader, 17,000 deep
/// under a hash, a chain of 22,000 closures dropped. Each now ends as an
/// error of its own cell, or simply works, and the other session answers
/// after every one of them.
#[tokio::test(flavor = "multi_thread")]
async fn a_runaway_cell_fails_alone_and_another_session_keeps_working() {
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "echo",
        host_handler(|payload: HostRequestPayload| async move { Ok(payload.data) }),
    );
    let runaway = SchemeKernelProvisioner::new(handlers, "/");
    let other = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/");
    cell(
        &runaway,
        "(define (nest n acc) (if (= n 0) acc (nest (- n 1) (list acc))))
         (define deep (nest 100000 1))
         (define (parens n) (string-append (make-string n #\\() (make-string n #\\))))",
    )
    .await
    .unwrap();
    let too_deep_code = Err("the code is nested deeper than 1000 leve".to_string());
    let too_deep_data = Err("the value is nested deeper than 128 leve".to_string());
    let too_many = Err("the count is over 16777216, the most ele".to_string());
    let too_big = Err("the number is over 16777216 bits, the mo".to_string());
    let shapes = [
        // Source: written out, quoted, and built at run time.
        (
            format!("{}1{}", "(+ 1 ".repeat(5_000), ")".repeat(5_000)),
            too_deep_code.clone(),
        ),
        (
            format!(
                "(define q '{}1{}) 1",
                "(".repeat(100_000),
                ")".repeat(100_000)
            ),
            too_deep_code.clone(),
        ),
        (format!("{}1", "'".repeat(100_000)), too_deep_code.clone()),
        (
            "(eval-string (parens 100000))".to_string(),
            too_deep_code.clone(),
        ),
        (
            "(read (open-input-string (parens 100000)))".to_string(),
            too_deep_code.clone(),
        ),
        ("(eval deep)".to_string(), too_deep_code.clone()),
        // Values on their way to the host.
        (
            "(value->jsexpr-string deep)".to_string(),
            too_deep_data.clone(),
        ),
        (
            "(%host-request \"echo\" deep)".to_string(),
            too_deep_data.clone(),
        ),
        (
            "(%native \"fs-read\" deep)".to_string(),
            Err("fs-read: the options are not plain data:".to_string()),
        ),
        ("(%cell \"todo\" deep)".to_string(), too_deep_data.clone()),
        (
            "(string->jsexpr (string-append (make-string 100000 #\\[) (make-string 100000 #\\])))"
                .to_string(),
            Err("string->jsexpr failed: recursion limit e".to_string()),
        ),
        // Depth the kernel cannot see coming: the cell's stack holds it.
        (
            "(define (count n) (if (= n 0) 0 (+ 1 (count (- n 1))))) (count 1000000)".to_string(),
            Ok("1000000".to_string()),
        ),
        (
            "(hash-ref (hash deep 1) deep)".to_string(),
            Ok("1".to_string()),
        ),
        (
            "(equal? deep (nest 100000 1))".to_string(),
            Ok("#true".to_string()),
        ),
        (
            "(string-length (to-string deep))".to_string(),
            Ok("259".to_string()),
        ),
        (
            "(define (chain n acc) (if (= n 0) acc (chain (- n 1) (lambda () acc))))
             (define links (chain 1000000 1)) (set! links 1) links"
                .to_string(),
            Ok("1".to_string()),
        ),
        // Counts to allocate by.
        (
            "(make-string 100000000000 #\\a)".to_string(),
            too_many.clone(),
        ),
        ("(make-vector 100000000000 0)".to_string(), too_many.clone()),
        ("(make-bytes 100000000000 0)".to_string(), too_many.clone()),
        ("(range 0 100000000000)".to_string(), too_many.clone()),
        ("(expt 7 100000000000)".to_string(), too_big.clone()),
        (
            format!(
                "(define big \"{}\") 1",
                "a".repeat(crate::kernel::scheme::limits::SOURCE_BYTES)
            ),
            Err("the cell is 1048593 bytes of code and th".to_string()),
        ),
    ];
    let mut seen = Vec::new();
    let mut expected = Vec::new();
    for (code, outcome) in shapes {
        seen.push((
            cell(&runaway, &code).await,
            cell(&other, "(+ 1 2)").await,
            cell(&runaway, "(+ 2 2)").await,
        ));
        expected.push((outcome, Ok("3".to_string()), Ok("4".to_string())));
    }
    assert_eq!(seen, expected);
}

/// A count a builtin allocates by that is over the limit or negative, and a
/// number JSON has no form for: each is refused as its cell's error. The
/// counts here are just over the limit, so one that got through would be
/// seen as a value, not by the process dying.
#[tokio::test(flavor = "multi_thread")]
async fn an_oversized_count_or_a_number_json_cannot_take_is_its_cells_error() {
    let mut handlers = HostRequestHandlers::new();
    handlers.register(
        "echo",
        host_handler(|payload: HostRequestPayload| async move { Ok(payload.data) }),
    );
    let provisioner = SchemeKernelProvisioner::new(handlers, "/");
    let too_many = Err("the count is over 16777216, the most ele".to_string());
    let negative = Err("the count is negative: a builtin that bu".to_string());
    let not_finite = Err("the value holds a number that is not fin".to_string());
    let shapes = [
        ("(make-string -1 #\\a)", negative.clone()),
        ("(make-bytes -1 0)", negative.clone()),
        ("(make-bytevector -1 0)", negative.clone()),
        ("(make-immutable-vector -1 0)", negative.clone()),
        ("(range-vec -3 0)", negative.clone()),
        ("(make-string (- (expt 2 80)) #\\a)", negative.clone()),
        ("(make-string (expt 2 80) #\\a)", too_many.clone()),
        (
            "(read-bytes -1 (open-input-bytevector (bytes 1 2 3)))",
            negative.clone(),
        ),
        ("(vector-length (range-vec 0 20000000))", too_many.clone()),
        (
            "(vector-length (make-immutable-vector 20000000 0))",
            too_many.clone(),
        ),
        (
            "(bytes-length (read-bytes 20000000 (open-input-bytevector (bytes 1 2 3))))",
            too_many.clone(),
        ),
        (
            "(bytes-length (read-bytevector 20000000 (open-input-bytevector (bytes 1 2 3))))",
            too_many.clone(),
        ),
        ("(value->jsexpr-string (/ 0. 0.))", not_finite.clone()),
        (
            "(%host-request \"echo\" (hash 'a (list 1 (/ 1. 0.))))",
            not_finite.clone(),
        ),
        ("(%cell \"todo\" (- (/ 1. 0.)))", not_finite.clone()),
        // A call spread over the most elements a builtin builds in one
        // call fits the cell's stack.
        (
            "(apply + (range 16777216))",
            Ok("140737479966720".to_string()),
        ),
        // What the same builtins are for still works: a fill value, an
        // exponent and a shift are not counts.
        (
            "(list (make-vector 2 -1) (make-vector 1 100000000) (expt 2 -1) (arithmetic-shift 8 -1)
                   (range-vec 1 4) (make-string 2 #\\a) (value->jsexpr-string 1.5)
                   (read-bytes 2 (open-input-bytevector (bytes 1 2 3))))",
            Ok("(#(-1 -1) #(100000000) 1/2 4 #(1 2 3) \"aa\" \"1.5\" #u8(#x01 #x02))".to_string()),
        ),
    ];
    let mut seen = Vec::new();
    let mut expected = Vec::new();
    for (code, outcome) in shapes {
        seen.push((code, cell(&provisioner, code).await));
        expected.push((code, outcome));
    }
    assert_eq!(seen, expected);
}

/// An exact number or a vector that Chez would be asked to build past the
/// prelude's bounds, before anything could refuse it: each was measured to
/// end the process (out of memory) or to hold its cell in one step of Chez's
/// arithmetic no cancellation reaches, and each is refused as its cell's
/// error. A regression would end the process, so the table runs in a child
/// run of this test binary, which Linux keeps to 3 GiB of address space and
/// two minutes of CPU, and this test checks that child's outcome. Numbers
/// these builtins refused only for an argument over 2^24 are values.
#[test]
fn an_exact_number_or_a_read_vector_past_the_bounds_is_its_cells_error() {
    const CHILD: &str = "PA_CORE_TEST_NUMBER_BOUNDS_CHILD";
    let name = "kernel::scheme::limits::tests::\
                an_exact_number_or_a_read_vector_past_the_bounds_is_its_cells_error";
    if std::env::var_os(CHILD).is_none() {
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args([name, "--exact", "--test-threads=1"])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&child.stdout);
        assert!(
            child.status.success() && stdout.contains("1 passed"),
            "{}\n{stdout}\n{}",
            child.status,
            String::from_utf8_lossy(&child.stderr)
        );
        return;
    }
    #[cfg(target_os = "linux")]
    for (resource, limit) in [(libc::RLIMIT_AS, 3 << 30), (libc::RLIMIT_CPU, 120)] {
        let limit = libc::rlimit {
            rlim_cur: limit,
            rlim_max: limit,
        };
        // SAFETY: `limit` is a valid rlimit that outlives the call.
        assert_eq!(unsafe { libc::setrlimit(resource, &raw const limit) }, 0);
    }
    let too_big = Err("the number is over 16777216 bits, the mo".to_string());
    let too_many = Err("the count is over 16777216, the most ele".to_string());
    let shapes = [
        ("(expt 2 (- (expt 2 40)))", too_big.clone()),
        ("(expt 1/3 (- (expt 2 40)))", too_big.clone()),
        ("(expt 16777216 16777216)", too_big.clone()),
        ("(arithmetic-shift 1 (expt 2 40))", too_big.clone()),
        ("(string->number \"#e1e10000000000\")", too_big.clone()),
        ("(string->number \"#e1.1|99999999999\")", too_big.clone()),
        ("(string->number \"#e1s1000000000\" 16)", too_big.clone()),
        (
            "(read (open-input-string \"(a #e1e10000000000)\"))",
            too_big,
        ),
        (
            "(read (open-input-string \"#1000000000000(0)\"))",
            too_many.clone(),
        ),
        (
            "(read (open-input-string \"#100000000000vu8(0)\"))",
            too_many.clone(),
        ),
        // A read from where Chez's reader ends the symbol `ab` (or reads on
        // from inside the invalid number after it) meets a vector's length:
        // the port's whole text is refused.
        (
            "(read (open-input-string \"ab#e1#1000000000000(0)\"))",
            too_many,
        ),
        (
            "(list (expt 100000000 2) (expt 1e10 2) (arithmetic-shift 100000000 1)
                   (string->number \"#e1.5e3\") (string->number \"1e10000000000\")
                   (read (open-input-string \"#3(1)\")))",
            Ok("(10000000000000000 1e20 200000000 1500 +inf.0 #(1 1 1))".to_string()),
        ),
    ];
    let provisioner = SchemeKernelProvisioner::new(HostRequestHandlers::new(), "/");
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let mut seen = Vec::new();
    let mut expected = Vec::new();
    for (code, outcome) in shapes {
        seen.push((code, runtime.block_on(cell(&provisioner, code))));
        expected.push((code, outcome));
    }
    assert_eq!(seen, expected);
}
