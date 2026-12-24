//! The auto-retry unit battery: the retry-loop event surface and the
//! stream-drop retry pins.
use super::super::provider_retry::UNBOUNDED_BACKOFF_MS;
use super::*;
use pa_agent::types::{AssistantContent, AssistantMessageDiagnostic, TextContent, Usage};
use std::sync::Arc;
use std::sync::Mutex;

fn error_message(
    kind: Option<&str>,
    status: Option<u16>,
    retry_after_ms: Option<u64>,
) -> AssistantMessage {
    let details = serde_json::json!({
        "kind": kind,
        "status": status,
        "retryAfterMs": retry_after_ms,
    });
    AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: String::new(),
            text_signature: None,
        })],
        api: String::new(),
        provider: "test".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: Some(vec![AssistantMessageDiagnostic {
            kind: "provider_stream_failure".to_string(),
            timestamp: 0,
            error: None,
            details: Some(details),
        }]),
        usage: Usage::zero(),
        stop_reason: StopReason::Error,
        stop_reason_raw: None,
        error_message: Some("provider down".to_string()),
        timestamp: 0,
    }
}

fn ok_message() -> AssistantMessage {
    AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: "done".to_string(),
            text_signature: None,
        })],
        api: String::new(),
        provider: "test".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: None,
        usage: Usage::zero(),
        stop_reason: StopReason::Stop,
        stop_reason_raw: None,
        error_message: None,
        timestamp: 0,
    }
}

fn fast_policy() -> ProviderRetryPolicy {
    ProviderRetryPolicy {
        enabled: true,
        max_retries: 3,
        base_delay_ms: 5,
        max_retry_delay_ms: 50,
        max_delay_ms: UNBOUNDED_BACKOFF_MS,
    }
}

#[tokio::test]
async fn transient_failure_is_retried_until_success_with_events() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                let attempt = attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
                if attempt < 3 {
                    Ok(error_message(Some("server_error"), Some(500), None))
                } else {
                    Ok(ok_message())
                }
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 3);
    assert_eq!(message.stop_reason, StopReason::Stop);
    // Two retry starts (one per retry) and one success end. The delays
    // sit in the jitter band around the 5ms/10ms ladder steps
    // (jittered: [4, 7] and [8, 14] with the ±20% rounding headroom).
    let events = events.lock().unwrap().clone();
    assert_eq!(events.len(), 3, "two starts + one end: {events:?}");
    let shape_matches = matches!(
        events.as_slice(),
        [
            AutoRetryEvent::Start {
                attempt: 1,
                max_attempts: 3,
                error_message: error_one,
                ..
            },
            AutoRetryEvent::Start {
                attempt: 2,
                max_attempts: 3,
                error_message: error_two,
                ..
            },
            AutoRetryEvent::End {
                success: true,
                attempt: 2,
                final_error: None,
            },
        ] if error_one == "provider down" && error_two == "provider down"
    );
    assert!(shape_matches, "unexpected events: {events:?}");
    let delays: Vec<u64> = events
        .iter()
        .filter_map(|event| match event {
            AutoRetryEvent::Start { delay_ms, .. } => Some(*delay_ms),
            AutoRetryEvent::End { .. } => None,
        })
        .collect();
    assert_eq!(delays.len(), 2, "two retry starts: {events:?}");
    assert!(
        (4..=7).contains(&delays[0]) && (8..=14).contains(&delays[1]),
        "jittered delays {delays:?} outside the [4,7]/[8,14] bands"
    );
}

#[tokio::test]
async fn exhausted_retries_surface_the_final_error() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("server_error"), None, None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    // One initial attempt plus three retries.
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 4);
    assert_eq!(message.stop_reason, StopReason::Error);
    let events = events.lock().unwrap().clone();
    assert_eq!(
        events.last(),
        Some(&AutoRetryEvent::End {
            success: false,
            attempt: 3,
            final_error: Some("provider down".to_string()),
        })
    );
    assert_eq!(events.len(), 4); // three starts + one end
}

/// A configured budget above the episode ceiling still gives up at the
/// ceiling, on the same provider.
#[tokio::test]
async fn a_retry_budget_above_the_episode_ceiling_gives_up_at_the_ceiling() {
    let attempts = std::sync::atomic::AtomicUsize::new(0);
    let mut last_event = None;
    let policy = ProviderRetryPolicy {
        max_retries: 30,
        ..fast_policy()
    };
    run_turn_with_auto_retry(
        &policy,
        0,
        None,
        |_| {
            attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            async { Ok(error_message(Some("server_error"), None, None)) }
        },
        |event| {
            last_event = Some(event);
            async { Ok(()) }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        (attempts.into_inner(), last_event),
        (
            1 + MAX_TOTAL_PROVIDER_RETRIES as usize,
            Some(AutoRetryEvent::End {
                success: false,
                attempt: MAX_TOTAL_PROVIDER_RETRIES,
                final_error: Some("provider down".to_string()),
            })
        )
    );
}

/// Throttled retries stay at the first backoff step: the admission controller paces the
/// provider, so the retry ladder does not back off a second time.
#[tokio::test]
async fn throttled_retries_do_not_grow_the_backoff() {
    let mut script = vec![
        error_message(Some("rate_limit"), Some(429), None),
        error_message(Some("overloaded"), Some(529), None),
        error_message(Some("rate_limit"), Some(429), None),
        ok_message(),
    ]
    .into_iter();
    let mut waits = Vec::new();
    run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let next = script.next().expect("scripted attempt");
            async move { Ok(next) }
        },
        |_| async { Ok(()) },
        |delay| {
            waits.push(u64::try_from(delay.as_millis()).unwrap());
            async { true }
        },
        None,
        None,
    )
    .await
    .unwrap();
    // The first step (5ms) with its +-20% jitter; an exponential ladder reaches 20ms by the third.
    assert_eq!(
        waits
            .iter()
            .map(|wait| (4..=7).contains(wait))
            .collect::<Vec<_>>(),
        vec![true, true, true],
        "waits: {waits:?}"
    );
}

/// A failed turn carrying the `stream_drop` class (the provider ended
/// the response stream mid-block without a stop signal).
fn stream_drop_message() -> AssistantMessage {
    let details = serde_json::json!({
        "kind": "stream_drop",
        "providerErrorType": "stream_drop",
    });
    AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: String::new(),
            text_signature: None,
        })],
        api: String::new(),
        provider: "test".to_string(),
        model: "m".to_string(),
        response_model: None,
        response_id: None,
        diagnostics: Some(vec![AssistantMessageDiagnostic {
            kind: "provider_stream_failure".to_string(),
            timestamp: 0,
            error: None,
            details: Some(details),
        }]),
        usage: Usage::zero(),
        stop_reason: StopReason::Error,
        stop_reason_raw: None,
        error_message: Some(
            "Provider dropped the response stream (stream_drop): the stream ended inside a thinking block before the stop signal"
                .to_string(),
        ),
        timestamp: 0,
    }
}

/// The stream-drop pin (a): a provider that ends the stream mid-block
/// (the retryable `stream_drop` class) is retried — the re-issued turn
/// completes on the retry, never settling as the silent empty turn.
#[tokio::test]
async fn stream_drop_retries_until_the_turn_completes() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                let attempt = attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
                if attempt < 2 {
                    Ok(stream_drop_message())
                } else {
                    Ok(ok_message())
                }
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 2);
    assert_eq!(message.stop_reason, StopReason::Stop);
    let events = events.lock().unwrap().clone();
    // One retry start (naming the class), one success end.
    assert!(
        matches!(
            events.as_slice(),
            [
                AutoRetryEvent::Start {
                    attempt: 1,
                    error_message,
                    ..
                },
                AutoRetryEvent::End {
                    success: true,
                    attempt: 1,
                    final_error: None,
                }
            ] if error_message.contains("stream_drop")
                && error_message.contains("thinking block")
        ),
        "the retry fired for the drop: {events:?}"
    );
}

/// The stream-drop pin (b): when the drop exhausts the retries, the
/// failure row names the `stream_drop` class — never a silent empty
/// turn.
#[tokio::test]
async fn stream_drop_exhausts_retries_surfacing_the_class() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(stream_drop_message())
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    // One initial attempt plus three retries.
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 4);
    assert_eq!(message.stop_reason, StopReason::Error);
    let events = events.lock().unwrap().clone();
    let final_error = match events.last() {
        Some(AutoRetryEvent::End {
            success: false,
            attempt: 3,
            final_error: Some(final_error),
        }) => final_error.clone(),
        other => panic!("the exhaustion must disclose the class: {other:?}"),
    };
    assert!(
        final_error.contains("stream_drop") && final_error.contains("thinking block"),
        "the failure row names the stream_drop class: {final_error}"
    );
    assert_eq!(events.len(), 4); // three starts + one end
}

/// SANCTIONED DIVERGENCE (the 402 diagnosis): a permanent provider
/// failure on the first attempt still emits the failure-scoped
/// `auto_retry_end` (attempt 0) — the disclosure row must fire for
/// every provider failure, not only retry episodes.
#[tokio::test]
async fn permanent_failures_never_retry_but_disclose() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("invalid_request"), Some(400), None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(message.stop_reason, StopReason::Error);
    // No retry happened, but the failure still discloses at attempt 0:
    // the outcome row is failure-scoped, not episode-scoped.
    assert_eq!(
        events.lock().unwrap().as_slice(),
        &[AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("provider down".to_string()),
        }]
    );
}

/// THE 402 REGRESSION (the diagnosis's variant B): a wallet-drain 402
/// (the `payment_required` kind, classified by status regardless of
/// the body's `error.type` text) is permanent on the FIRST attempt —
/// no retry ladder burns 13-15s on a dead wallet — and the
/// failure-scoped disclosure still fires, so the turn never settles
/// as a silent empty message.
#[tokio::test]
async fn payment_failures_settle_once_with_the_disclosure() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("payment_required"), Some(402), None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(message.stop_reason, StopReason::Error);
    assert_eq!(
        events.lock().unwrap().as_slice(),
        &[AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("provider down".to_string()),
        }]
    );
}

/// TS #2472: a safety-filter failure (e.g. a `content_filter`
/// rejection) is a deterministic rejection — one attempt, no retry
/// loop — with the failure-scoped disclosure (attempt 0).
#[tokio::test]
async fn safety_failures_are_permanent_never_retry_but_disclose() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("safety"), Some(400), None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        attempts.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "a safety rejection must not retry"
    );
    assert_eq!(message.stop_reason, StopReason::Error);
    // The failure-scoped disclosure still fires at attempt 0.
    assert_eq!(
        events.lock().unwrap().as_slice(),
        &[AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("provider down".to_string()),
        }]
    );
}

/// A context overflow can never succeed unchanged (TS
/// `_isRetryableError`'s overflow guard): the turn surfaces the error
/// immediately so the compact-and-retry recovery owns it.
#[tokio::test]
async fn context_overflow_never_enters_the_retry_loop() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        200_000,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let mut overflow = error_message(None, None, None);
                overflow.diagnostics = None;
                overflow.error_message =
                    Some("prompt is too long: 213462 tokens > 200000 maximum".to_string());
                Ok(overflow)
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(message.stop_reason, StopReason::Error);
    assert!(events.lock().unwrap().is_empty());
}

#[tokio::test]
async fn cancelled_wait_aborts_with_retry_cancelled() {
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let mut attempts = 0;
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            attempts += 1;
            async { Ok(error_message(Some("server_error"), None, None)) }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { false },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts, 1);
    assert_eq!(message.stop_reason, StopReason::Aborted);
    // TS `_retryAfterDelay`'s abort path closes the started retry.
    assert_eq!(
        events.lock().unwrap().last(),
        Some(&AutoRetryEvent::End {
            success: false,
            attempt: 1,
            final_error: Some("Retry cancelled".to_string()),
        })
    );
}

#[tokio::test]
async fn aborted_signal_racing_failure_stops_aborted() {
    let controller = pa_agent::abort::AbortController::new();
    controller.abort();
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        Some(&controller.signal()),
        |_| async { Ok(error_message(Some("server_error"), None, None)) },
        |_| async { Ok(()) },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(message.stop_reason, StopReason::Aborted);
}

/// A quota reset beyond the retry cap fails the turn at once with the
/// provider's raw error: one attempt, no wait, no wrapping sentence.
#[tokio::test]
async fn a_quota_reset_beyond_the_cap_fails_at_once_with_the_raw_error() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let waits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let waits_for_wait = Arc::clone(&waits);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(
                    Some("rate_limit"),
                    Some(429),
                    Some(4_363_000),
                ))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        move |_| {
            waits_for_wait.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            async { true }
        },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        (
            attempts.load(std::sync::atomic::Ordering::SeqCst),
            waits.load(std::sync::atomic::Ordering::SeqCst),
            message.stop_reason,
            events.lock().unwrap().clone(),
        ),
        (
            1,
            0,
            StopReason::Error,
            vec![AutoRetryEvent::End {
                success: false,
                attempt: 0,
                final_error: Some("provider down".to_string()),
            }],
        )
    );
}

/// An armed quota fallback retries once, at once (no wait); the fallback's
/// own quota failure ends the turn with the raw error plus the host's note,
/// and the seam sees each failure's reset.
#[tokio::test]
async fn an_armed_quota_fallback_retries_once_at_once_then_fails_with_its_note() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let waits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let consulted = Arc::new(Mutex::new(Vec::new()));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let waits_for_wait = Arc::clone(&waits);
    let consulted_for_seam = Arc::clone(&consulted);
    let mut arm = move |_message: &AssistantMessage, retry_after_ms: u64| -> QuotaFallbackFuture {
        let mut consulted = consulted_for_seam.lock().unwrap();
        consulted.push(retry_after_ms);
        let decision = if consulted.len() == 1 {
            QuotaFallback::Armed {
                provider: "fallback".to_string(),
                notice: "using fallback credential".to_string(),
            }
        } else {
            QuotaFallback::Unavailable {
                reason: "the fallback was tried too".to_string(),
            }
        };
        Box::pin(async move { decision })
    };
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(
                    Some("rate_limit"),
                    Some(429),
                    Some(17_209_000),
                ))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        move |_| {
            waits_for_wait.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            async { true }
        },
        None,
        Some(&mut arm),
    )
    .await
    .unwrap();
    let final_error = "provider down\n\nQuota fallback: the fallback was tried too.".to_string();
    assert_eq!(
        (
            attempts.load(std::sync::atomic::Ordering::SeqCst),
            waits.load(std::sync::atomic::Ordering::SeqCst),
            consulted.lock().unwrap().clone(),
            message.error_message,
            events.lock().unwrap().clone(),
        ),
        (
            2,
            0,
            vec![17_209_000, 17_209_000],
            Some(final_error.clone()),
            vec![
                AutoRetryEvent::Start {
                    attempt: 1,
                    max_attempts: 3,
                    delay_ms: 0,
                    error_message: "using fallback credential".to_string(),
                },
                AutoRetryEvent::End {
                    success: false,
                    attempt: 1,
                    final_error: Some(final_error),
                },
            ],
        )
    );
}

/// A disabled retry policy never retries, but a provider failure
/// still settles with the failure-scoped disclosure (attempt 0).
#[tokio::test]
async fn disabled_policy_never_retries_but_discloses() {
    let policy = ProviderRetryPolicy {
        enabled: false,
        ..fast_policy()
    };
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &policy,
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("server_error"), None, None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(message.stop_reason, StopReason::Error);
    assert_eq!(
        events.lock().unwrap().as_slice(),
        &[AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("provider down".to_string()),
        }]
    );
}

#[tokio::test]
async fn attempt_errors_propagate() {
    let error = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| async { Err(anyhow::anyhow!("turn crashed")) },
        |_| async { Ok(()) },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap_err();
    assert_eq!(error.to_string(), "turn crashed");
}

/// The router's tool-use 404 ("No endpoints found that support tool
/// use") is a permanent capability mismatch: the turn surfaces after
/// one attempt with the failure-scoped disclosure (attempt 0), like
/// the other non-retryable provider failures.
#[tokio::test]
async fn unsupported_tool_failures_surface_with_the_disclosure() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let mut unsupported = error_message(Some("invalid_request"), Some(404), None);
                unsupported.error_message =
                    Some("404 No endpoints found that support tool use.".to_string());
                Ok(unsupported)
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(message.stop_reason, StopReason::Error);
    // A provider rejection with a recorded stream failure discloses
    // even though no retry ran.
    assert_eq!(
        events.lock().unwrap().as_slice(),
        &[AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("404 No endpoints found that support tool use.".to_string()),
        }]
    );
}

/// A credential rejection whose recovery cannot refresh the credential ends
/// the turn with the recovery's error instead of retrying the rejected key.
#[tokio::test]
async fn an_auth_rejection_whose_recovery_ends_the_turn_never_retries() {
    let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let recoveries = Arc::new(Mutex::new(Vec::new()));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let recoveries_for_seam = Arc::clone(&recoveries);
    let mut recovery = move |message: &AssistantMessage| {
        recoveries_for_seam
            .lock()
            .unwrap()
            .push(message.provider.clone());
        Box::pin(async { AuthRecovery::EndTurn("sign in again".to_string()) }) as AuthRecoveryFuture
    };
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |_| {
            let attempts = Arc::clone(&attempts);
            async move {
                attempts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(error_message(Some("auth"), Some(401), None))
            }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        Some(&mut recovery),
        None,
    )
    .await
    .unwrap();
    assert_eq!(attempts.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert_eq!(*recoveries.lock().unwrap(), vec!["test".to_string()]);
    assert_eq!(message.error_message.as_deref(), Some("sign in again"));
    assert_eq!(
        *events.lock().unwrap(),
        vec![AutoRetryEvent::End {
            success: false,
            attempt: 0,
            final_error: Some("sign in again".to_string()),
        }]
    );
}

#[tokio::test]
async fn a_stalled_reply_is_continued_behind_its_guidance_up_to_the_cap() {
    let text_reply = |text: &str| AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: text.to_string(),
            text_signature: None,
        })],
        ..ok_message()
    };
    let replies = Arc::new(Mutex::new(vec![
        text_reply("Found it. Let me fix the parser now."),
        text_reply("<tool_call>{\"name\": \"eval\"}</tool_call>"),
        text_reply("Next, I'll rerun the tests."),
    ]));
    let attempts = Arc::new(Mutex::new(Vec::new()));
    let events = Arc::new(Mutex::new(Vec::new()));
    let events_for_emit = Arc::clone(&events);
    let message = run_turn_with_auto_retry(
        &fast_policy(),
        0,
        None,
        |attempt| {
            attempts.lock().unwrap().push(attempt);
            let reply = replies.lock().unwrap().remove(0);
            async move { Ok(reply) }
        },
        move |event| {
            let events = Arc::clone(&events_for_emit);
            async move {
                events.lock().unwrap().push(event);
                Ok(())
            }
        },
        |_| async { true },
        None,
        None,
    )
    .await
    .unwrap();
    // Two stalls are continued, each with its own guidance; the third ends
    // the turn on its reply, as a reply with no recovery would.
    assert_eq!(
        attempts.lock().unwrap().clone(),
        vec![
            TurnAttempt::First,
            TurnAttempt::ContinueAfterStalledReply(StalledReply::AnnouncedAction),
            TurnAttempt::ContinueAfterStalledReply(StalledReply::TextToolCall),
        ]
    );
    assert_eq!(message, text_reply("Next, I'll rerun the tests."));
    assert_eq!(events.lock().unwrap().clone(), Vec::new());
}

/// A stream that dropped inside a reply's text is continued twice in a row, and the third drop in
/// a row is retried under the policy; a drop that cut a tool call is retried at once.
#[tokio::test]
async fn a_text_stream_drop_is_continued_up_to_the_cap_and_a_tool_call_drop_is_retried() {
    let text_drop = || AssistantMessage {
        content: vec![AssistantContent::Text(TextContent {
            text: "The first half".to_string(),
            text_signature: None,
        })],
        ..stream_drop_message()
    };
    let call_drop = || AssistantMessage {
        content: vec![
            AssistantContent::Text(TextContent {
                text: "Running it.".to_string(),
                text_signature: None,
            }),
            AssistantContent::ToolCall(pa_agent::types::ToolCall {
                id: "c1".to_string(),
                name: "eval".to_string(),
                arguments: serde_json::json!({ "code": "(bash \"ma" }),
                thought_signature: None,
            }),
        ],
        ..stream_drop_message()
    };
    let mut seen = Vec::new();
    for replies in [
        vec![text_drop(), text_drop(), text_drop(), ok_message()],
        vec![call_drop(), ok_message()],
    ] {
        let replies = Mutex::new(replies);
        let attempts = Mutex::new(Vec::new());
        let message = run_turn_with_auto_retry(
            &fast_policy(),
            0,
            None,
            |attempt| {
                attempts.lock().unwrap().push(attempt);
                let reply = replies.lock().unwrap().remove(0);
                async move { Ok(reply) }
            },
            |_| async { Ok(()) },
            |_| async { true },
            None,
            None,
        )
        .await
        .unwrap();
        assert_eq!(message, ok_message());
        seen.push(attempts.into_inner().unwrap());
    }
    assert_eq!(
        seen,
        vec![
            vec![
                TurnAttempt::First,
                TurnAttempt::ContinueAfterStreamDrop,
                TurnAttempt::ContinueAfterStreamDrop,
                TurnAttempt::Retry,
            ],
            vec![TurnAttempt::First, TurnAttempt::Retry],
        ]
    );
}
