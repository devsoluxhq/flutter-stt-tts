use async_openai::{
    config::OpenAIConfig,
    error::OpenAIError,
    middleware::ReqwestService,
    types::chat::{
        ChatCompletionRequestUserMessageArgs, CreateChatCompletionRequestArgs, FinishReason,
    },
    Client,
};
use futures_util::StreamExt;
use serde::Deserialize;
use std::{
    panic::{catch_unwind, AssertUnwindSafe},
    ptr, slice,
    time::Duration,
};
use tokio::{
    runtime::{Builder, Runtime},
    sync::mpsc,
    task::JoinHandle,
};

// A 64 KiB prompt can expand to six JSON bytes per control character.
// Include the bounded key, model and JSON framing in the input-byte budget.
const MAX_REQUEST_BYTES: usize = 400 * 1024;
const MAX_DELTA_BYTES: usize = 4096;
const MAX_RESPONSE_BYTES: usize = 256 * 1024;
const QUEUE_CAPACITY: usize = 16;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
enum Failure {
    Authentication = 1,
    PermissionDenied = 2,
    Network = 3,
    Timeout = 4,
    RateLimited = 5,
    Unavailable = 6,
    Configuration = 7,
    ContentRefused = 8,
    Protocol = 9,
    ResourceLimit = 10,
    Internal = 12,
}

enum Event {
    Delta(String),
    Done,
    Failed(Failure),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    api_key: String,
    model: String,
    prompt: String,
    max_completion_tokens: u32,
}

struct Job {
    events: mpsc::Receiver<Event>,
    task: JoinHandle<()>,
    pending: Option<Event>,
}

impl Drop for Job {
    fn drop(&mut self) {
        self.events.close();
        self.task.abort();
    }
}

pub struct Context {
    runtime: Option<Runtime>,
    job: Option<Job>,
}

impl Drop for Context {
    fn drop(&mut self) {
        self.job.take(); // Receiver closes and abort is requested before runtime shutdown.
        if let Some(runtime) = self.runtime.take() {
            // No bridge-owned blocking jobs exist. Resolver/TLS work may outlive
            // this call, but its owned data never dereferences this FFI context.
            runtime.shutdown_background();
        }
    }
}

fn classify(error: OpenAIError) -> Failure {
    match error {
        OpenAIError::ApiError(error) => {
            // Never route an explicit provider safety refusal to another model.
            if matches!(
                error.api_error.code.as_deref(),
                Some("content_policy_violation" | "content_filter" | "safety_violation")
            ) {
                return Failure::ContentRefused;
            }
            match error.status_code.as_u16() {
                401 => Failure::Authentication,
                403 => Failure::PermissionDenied,
                408 | 504 => Failure::Timeout,
                429 => Failure::RateLimited,
                500..=599 => Failure::Unavailable,
                400 | 404 | 405 | 413 | 422 => Failure::Configuration,
                _ => Failure::Protocol,
            }
        }
        OpenAIError::Reqwest(error) if error.is_timeout() => Failure::Timeout,
        OpenAIError::Reqwest(_) => Failure::Network,
        OpenAIError::StreamError(_) => Failure::Network,
        OpenAIError::InvalidArgument(_) => Failure::Configuration,
        _ => Failure::Protocol,
    }
}

async fn run(request: Request, tx: &mpsc::Sender<Event>) -> Result<(), Failure> {
    let Request {
        api_key,
        model,
        prompt,
        max_completion_tokens,
    } = request;
    let http = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .read_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(90))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| Failure::Configuration)?;
    // A caller/environment cannot redirect credentials to another API base.
    let config = OpenAIConfig::new()
        .with_api_base("https://api.openai.com/v1")
        .with_org_id("")
        .with_project_id("")
        .with_api_key(api_key);
    // with_http_client would retain the SDK's default retry executor.
    // Install the bare transport service to give fallback ownership to Dart.
    let client = Client::with_config(config).with_http_service(ReqwestService::new(http));
    run_completion(client, model, prompt, max_completion_tokens, tx).await
}

// Tests supply a loopback HTTP service through this private seam. Production
// calls reach it only through run(), whose OpenAI endpoint is a fixed constant.
async fn run_completion(
    client: Client<OpenAIConfig>,
    model: String,
    prompt: String,
    max_completion_tokens: u32,
    tx: &mpsc::Sender<Event>,
) -> Result<(), Failure> {
    let user = ChatCompletionRequestUserMessageArgs::default()
        .content(prompt)
        .build()
        .map_err(classify)?;
    let request = CreateChatCompletionRequestArgs::default()
        .model(model)
        .messages([user.into()])
        .max_completion_tokens(max_completion_tokens)
        .store(false)
        .build()
        .map_err(classify)?;
    // Retry middleware is deliberately absent: the router owns outage fallback.
    let mut stream = client
        .chat()
        .create_stream(request)
        .await
        .map_err(classify)?;
    let mut bytes_sent = 0_usize;
    let mut finished = false;
    while let Some(chunk) = stream.next().await {
        for choice in chunk.map_err(classify)?.choices {
            if choice.index != 0 {
                return Err(Failure::Protocol);
            }
            if choice
                .delta
                .refusal
                .as_deref()
                .is_some_and(|v| !v.is_empty())
                || choice.finish_reason == Some(FinishReason::ContentFilter)
            {
                return Err(Failure::ContentRefused);
            }
            if choice.delta.tool_calls.is_some() {
                return Err(Failure::Protocol);
            }
            if let Some(delta) = choice.delta.content {
                bytes_sent = bytes_sent
                    .checked_add(delta.len())
                    .ok_or(Failure::ResourceLimit)?;
                if bytes_sent > MAX_RESPONSE_BYTES {
                    return Err(Failure::ResourceLimit);
                }
                // Preserve UTF-8 boundaries; queued payload is at most 16 * 4 KiB.
                let mut remaining = delta.as_str();
                while !remaining.is_empty() {
                    let mut end = remaining.len().min(MAX_DELTA_BYTES);
                    while !remaining.is_char_boundary(end) {
                        end -= 1;
                    }
                    tx.send(Event::Delta(remaining[..end].to_owned()))
                        .await
                        .map_err(|_| Failure::Internal)?;
                    remaining = &remaining[end..];
                }
            }
            match choice.finish_reason {
                Some(FinishReason::Stop | FinishReason::Length) => finished = true,
                Some(_) => return Err(Failure::Protocol),
                None => {}
            }
        }
    }
    if !finished {
        // An abruptly closed SSE stream must not masquerade as a complete answer.
        return Err(Failure::Network);
    }
    Ok(())
}

#[no_mangle]
pub extern "C" fn stt_openai_create() -> *mut Context {
    catch_unwind(|| {
        let runtime = match Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
        {
            Ok(value) => value,
            Err(_) => return ptr::null_mut(),
        };
        Box::into_raw(Box::new(Context {
            runtime: Some(runtime),
            job: None,
        }))
    })
    .unwrap_or(ptr::null_mut())
}

/// Caller must own a live handle and readable request bytes for this call only.
#[no_mangle]
pub unsafe extern "C" fn stt_openai_start(
    context: *mut Context,
    bytes: *const u8,
    length: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if context.is_null() || bytes.is_null() || length == 0 || length > MAX_REQUEST_BYTES {
            return -1;
        }
        let context = unsafe { &mut *context };
        if context.job.is_some() {
            return -1;
        }
        let request: Request =
            match serde_json::from_slice(unsafe { slice::from_raw_parts(bytes, length) }) {
                Ok(value) => value,
                Err(_) => return -1,
            };
        if request.api_key.is_empty()
            || request.api_key.len() > 4096
            || !request.api_key.bytes().all(|b| (33..=126).contains(&b))
            || request.model.is_empty()
            || request.model.len() > 128
            || !request.model.bytes().all(|b| (33..=126).contains(&b))
            || request.prompt.trim().is_empty()
            || request.prompt.len() > 64 * 1024
            || !(1..=4096).contains(&request.max_completion_tokens)
        {
            return -1;
        }
        let (tx, events) = mpsc::channel(QUEUE_CAPACITY);
        let task = context
            .runtime
            .as_ref()
            .expect("live context runtime")
            .spawn(async move {
                let final_event = match run(request, &tx).await {
                    Ok(()) => Event::Done,
                    Err(error) => Event::Failed(error),
                };
                let _ = tx.send(final_event).await;
            });
        context.job = Some(Job {
            events,
            task,
            pending: None,
        });
        0
    }))
    .unwrap_or(-2)
}

/// Nonblocking. No native-owned pointer crosses into Dart.
#[no_mangle]
pub unsafe extern "C" fn stt_openai_poll(
    context: *mut Context,
    bytes: *mut u8,
    capacity: usize,
    written: *mut usize,
    event: *mut u32,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if context.is_null() || bytes.is_null() || written.is_null() || event.is_null() {
            return -1;
        }
        unsafe {
            *written = 0;
            *event = 0;
        }
        let context = unsafe { &mut *context };
        let job = match context.job.as_mut() {
            Some(value) => value,
            None => return -1,
        };
        let next = match job.pending.take() {
            Some(value) => value,
            None => match job.events.try_recv() {
                Ok(value) => value,
                Err(mpsc::error::TryRecvError::Empty) => return 0,
                Err(mpsc::error::TryRecvError::Disconnected) => Event::Failed(Failure::Internal),
            },
        };
        match next {
            Event::Delta(delta) => {
                if delta.len() > capacity {
                    job.pending = Some(Event::Delta(delta));
                    return -3;
                }
                unsafe {
                    ptr::copy_nonoverlapping(delta.as_ptr(), bytes, delta.len());
                    *written = delta.len();
                    *event = 1;
                }
            }
            Event::Done => {
                unsafe {
                    *event = 2;
                }
                context.job.take();
            }
            Event::Failed(failure) => {
                unsafe {
                    *event = 100 + failure as u32;
                }
                context.job.take();
            }
        }
        0
    }))
    .unwrap_or(-2)
}

#[no_mangle]
pub unsafe extern "C" fn stt_openai_cancel(context: *mut Context) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if context.is_null() {
            return -1;
        }
        unsafe { &mut *context }.job.take();
        0
    }))
    .unwrap_or(-2)
}

#[no_mangle]
pub unsafe extern "C" fn stt_openai_destroy(context: *mut Context) {
    // All jobs own their memory. Aborted futures do not access the freed Context.
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !context.is_null() {
            drop(unsafe { Box::from_raw(context) });
        }
    }));
}

#[cfg(test)]
#[path = "openai_tests.rs"]
mod tests;
