use super::*;
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    thread,
    time::Instant,
};

fn runtime() -> Runtime {
    Builder::new_current_thread().enable_all().build().unwrap()
}

fn read_request(socket: &mut TcpStream) -> Vec<u8> {
    socket
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut request = Vec::new();
    let mut chunk = [0_u8; 4096];
    loop {
        let size = socket.read(&mut chunk).unwrap();
        assert!(size > 0, "request ended before its complete body");
        request.extend_from_slice(&chunk[..size]);
        if let Some(end) = request.windows(4).position(|window| window == b"\r\n\r\n") {
            let headers = String::from_utf8_lossy(&request[..end]).to_ascii_lowercase();
            let length = headers
                .lines()
                .find_map(|line| {
                    line.strip_prefix("content-length:")
                        .map(|v| v.trim().parse::<usize>().unwrap())
                })
                .unwrap_or(0);
            if request.len() >= end + 4 + length {
                return request;
            }
        }
        assert!(request.len() < MAX_REQUEST_BYTES);
    }
}

fn fixture(
    status: u16,
    content_type: &str,
    body: Vec<u8>,
) -> (Client<OpenAIConfig>, thread::JoinHandle<Vec<u8>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let content_type = content_type.to_owned();
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let request = read_request(&mut socket);
        let headers = format!("HTTP/1.1 {status} Test\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
        socket.write_all(headers.as_bytes()).unwrap();
        // Oversized fixtures intentionally allow the client to close early.
        let _ = socket.write_all(&body);
        request
    });
    (test_client(&format!("http://{address}/v1")), server)
}

fn test_client(base: &str) -> Client<OpenAIConfig> {
    let http = reqwest::Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(2))
        .read_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(4))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap();
    Client::with_config(
        OpenAIConfig::new()
            .with_api_base(base)
            .with_api_key("fake-local-fixture-key"),
    )
    .with_http_service(ReqwestService::new(http))
}

fn complete(client: Client<OpenAIConfig>) -> (Result<(), Failure>, Vec<String>) {
    runtime().block_on(async {
        let (tx, mut receiver) = mpsc::channel(QUEUE_CAPACITY);
        let task = tokio::spawn(async move {
            run_completion(
                client,
                "fixture-model".into(),
                "fixture prompt".into(),
                256,
                &tx,
            )
            .await
        });
        let mut deltas = Vec::new();
        while let Some(event) = receiver.recv().await {
            match event {
                Event::Delta(value) => deltas.push(value),
                _ => panic!("completion helper emitted an unexpected event"),
            }
        }
        (task.await.unwrap(), deltas)
    })
}

fn chunk(delta: serde_json::Value, finish: serde_json::Value) -> String {
    format!(
        "data: {}\n\n",
        serde_json::json!({
            "id": "fixture", "object": "chat.completion.chunk", "created": 0,
            "model": "fixture-model",
            "choices": [{"index":0,"delta":delta,"finish_reason":finish}]
        })
    )
}

#[test]
fn streamed_unicode_is_ordered_and_each_ffi_delta_is_bounded() {
    let text = "Grüße. 🦀 ".repeat(1600);
    let body = format!(
        "{}{}data: [DONE]\n\n",
        chunk(serde_json::json!({"content":text}), serde_json::Value::Null),
        chunk(serde_json::json!({}), serde_json::json!("stop"))
    );
    let (client, server) = fixture(200, "text/event-stream", body.into_bytes());
    let (result, deltas) = complete(client);
    assert_eq!(result, Ok(()));
    assert_eq!(deltas.concat(), text);
    assert!(deltas.iter().all(|value| value.len() <= MAX_DELTA_BYTES));
    let request = server.join().unwrap();
    let end = request.windows(4).position(|v| v == b"\r\n\r\n").unwrap() + 4;
    let json: serde_json::Value = serde_json::from_slice(&request[end..]).unwrap();
    assert_eq!(json["store"], false);
    assert_eq!(json["max_completion_tokens"], 256);
    assert!(json.get("tools").is_none_or(|value| value.is_null()));
}

#[test]
fn http_status_survives_non_json_error_body_without_retry() {
    for (status, expected) in [
        (401, Failure::Authentication),
        (403, Failure::PermissionDenied),
        (408, Failure::Timeout),
        (429, Failure::RateLimited),
        (503, Failure::Unavailable),
        (404, Failure::Configuration),
    ] {
        let (client, server) = fixture(
            status,
            "text/html",
            b"<p>private provider body</p>".to_vec(),
        );
        assert_eq!(complete(client).0, Err(expected));
        server.join().unwrap();
    }
}

#[test]
fn explicit_http_refusal_is_not_authentication_fallback() {
    let body = serde_json::json!({"error":{"message":"private provider text","type":"invalid_request_error","param":null,"code":"content_policy_violation"}});
    let (client, server) = fixture(403, "application/json", serde_json::to_vec(&body).unwrap());
    assert_eq!(complete(client).0, Err(Failure::ContentRefused));
    server.join().unwrap();
}

#[test]
fn refusal_and_content_filter_stop_the_stream() {
    for (delta, finish) in [
        (
            serde_json::json!({"refusal":"provider refusal"}),
            serde_json::Value::Null,
        ),
        (serde_json::json!({}), serde_json::json!("content_filter")),
    ] {
        let (client, server) = fixture(200, "text/event-stream", chunk(delta, finish).into_bytes());
        let (result, deltas) = complete(client);
        assert_eq!(result, Err(Failure::ContentRefused));
        assert!(deltas.is_empty());
        server.join().unwrap();
    }
}

#[test]
fn abrupt_eof_is_not_a_successful_answer() {
    let (client, server) = fixture(
        200,
        "text/event-stream",
        chunk(
            serde_json::json!({"content":"partial"}),
            serde_json::Value::Null,
        )
        .into_bytes(),
    );
    let (result, deltas) = complete(client);
    assert_eq!(result, Err(Failure::Network));
    assert_eq!(deltas.concat(), "partial");
    server.join().unwrap();
}

#[test]
fn malformed_json_is_typed_protocol_failure() {
    let (client, server) = fixture(
        200,
        "text/event-stream",
        b"data: not-json-private-provider-text\n\n".to_vec(),
    );
    assert_eq!(complete(client).0, Err(Failure::Protocol));
    server.join().unwrap();
}

#[test]
fn unterminated_sse_is_rejected_at_the_raw_byte_budget() {
    let mut body = b"data: ".to_vec();
    body.extend(vec![b'x'; 513 * 1024]);
    let (client, server) = fixture(200, "text/event-stream", body);
    let (result, deltas) = complete(client);
    assert_eq!(result, Err(Failure::Network));
    assert!(deltas.is_empty());
    server.join().unwrap();
}

#[test]
fn oversized_provider_error_keeps_status() {
    let (client, server) = fixture(401, "application/json", vec![b'x'; 17 * 1024]);
    assert_eq!(complete(client).0, Err(Failure::Authentication));
    server.join().unwrap();
}

#[test]
fn oversized_text_stops_before_entering_the_ffi_queue() {
    let body = chunk(
        serde_json::json!({"content":"x".repeat(MAX_RESPONSE_BYTES + 1)}),
        serde_json::Value::Null,
    );
    let (client, server) = fixture(200, "text/event-stream", body.into_bytes());
    let (result, deltas) = complete(client);
    assert_eq!(result, Err(Failure::ResourceLimit));
    assert!(deltas.is_empty());
    server.join().unwrap();
}

#[test]
fn slow_error_body_has_a_total_deadline_and_preserves_status() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        read_request(&mut socket);
        socket
            .write_all(b"HTTP/1.1 401 Test\r\nContent-Length: 99999\r\nConnection: close\r\n\r\nx")
            .unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut value = [0_u8; 1];
        let _ = socket.read(&mut value);
    });
    let started = Instant::now();
    assert_eq!(
        complete(test_client(&format!("http://{address}/v1"))).0,
        Err(Failure::Authentication)
    );
    assert!(started.elapsed() < Duration::from_millis(500));
    server.join().unwrap();
}

#[test]
fn dropping_idle_stream_terminates_the_owned_http_request() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let closed = Arc::new(AtomicBool::new(false));
    let observed = closed.clone();
    let (headers_sent, headers_received) = std::sync::mpsc::channel();
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        read_request(&mut socket);
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n").unwrap();
        headers_sent.send(()).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut value = [0_u8; 1];
        observed.store(matches!(socket.read(&mut value), Ok(0)), Ordering::SeqCst);
    });
    let rt = Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .unwrap();
    let (tx, _receiver) = mpsc::channel(QUEUE_CAPACITY);
    let client = test_client(&format!("http://{address}/v1"));
    let task = rt.spawn(async move {
        run_completion(client, "fixture".into(), "fixture".into(), 16, &tx).await
    });
    headers_received
        .recv_timeout(Duration::from_secs(2))
        .unwrap();
    task.abort();
    assert!(rt.block_on(task).unwrap_err().is_cancelled());
    server.join().unwrap();
    assert!(closed.load(Ordering::SeqCst));
}

#[test]
fn maximum_json_expansion_fits_the_native_request_bound() {
    let value = serde_json::json!({"api_key":"\\".repeat(4096),"model":"\\".repeat(128),"prompt":"\u{0001}".repeat(65536),"max_completion_tokens":4096});
    let encoded = serde_json::to_vec(&value).unwrap();
    assert!(encoded.len() > 96 * 1024);
    assert!(encoded.len() <= MAX_REQUEST_BYTES);
    let request: Request = serde_json::from_slice(&encoded).unwrap();
    assert_eq!(request.prompt.len(), 65536);
}

#[test]
fn ffi_null_arguments_are_rejected_without_unwinding() {
    unsafe {
        assert_eq!(stt_openai_start(ptr::null_mut(), ptr::null(), 1), -1);
        assert_eq!(
            stt_openai_poll(
                ptr::null_mut(),
                ptr::null_mut(),
                0,
                ptr::null_mut(),
                ptr::null_mut()
            ),
            -1
        );
        assert_eq!(stt_openai_cancel(ptr::null_mut()), -1);
        stt_openai_destroy(ptr::null_mut());
    }
}

#[test]
fn ffi_poll_retains_oversized_event_then_releases_context() {
    unsafe {
        let context = stt_openai_create();
        assert!(!context.is_null());
        let (tx, events) = mpsc::channel(QUEUE_CAPACITY);
        tx.try_send(Event::Delta("Grüße".into())).ok().unwrap();
        tx.try_send(Event::Done).ok().unwrap();
        let task = (*context).runtime.as_ref().unwrap().spawn(async {});
        (*context).job = Some(Job {
            events,
            task,
            pending: None,
        });
        let mut bytes = [0_u8; 64];
        let mut written = 999;
        let mut event = 999;
        assert_eq!(
            stt_openai_poll(context, bytes.as_mut_ptr(), 1, &mut written, &mut event),
            -3
        );
        assert_eq!((written, event), (0, 0));
        assert_eq!(
            stt_openai_poll(
                context,
                bytes.as_mut_ptr(),
                bytes.len(),
                &mut written,
                &mut event
            ),
            0
        );
        assert_eq!(event, 1);
        assert_eq!(std::str::from_utf8(&bytes[..written]).unwrap(), "Grüße");
        assert_eq!(
            stt_openai_poll(
                context,
                bytes.as_mut_ptr(),
                bytes.len(),
                &mut written,
                &mut event
            ),
            0
        );
        assert_eq!((written, event), (0, 2));
        assert!((*context).job.is_none());
        assert_eq!(stt_openai_cancel(context), 0);
        stt_openai_destroy(context);
    }
}

#[test]
fn ffi_rejects_invalid_request_and_releases_repeated_contexts() {
    for _ in 0..25 {
        unsafe {
            let context = stt_openai_create();
            assert!(!context.is_null());
            let bytes = b"{\"api_key\":\"bad key\",\"model\":\"x\",\"prompt\":\"x\",\"max_completion_tokens\":1}";
            assert_eq!(stt_openai_start(context, bytes.as_ptr(), bytes.len()), -1);
            assert!((*context).job.is_none());
            stt_openai_destroy(context);
        }
    }
}
