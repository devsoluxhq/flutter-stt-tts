#!/usr/bin/env python3
"""Reproduce the reviewed, MIT-licensed async-openai 0.42.0 source hardening.

Input is the extracted crates.io 0.42.0 distribution, not a Git checkout.
The full input tree digest must match before any destination is written.
"""
from __future__ import annotations
import argparse
import difflib
import hashlib
from pathlib import Path
import shutil

EXPECTED = "553fe8aa7cf2a52c973a2a06a205f9d3f11f5bec9b0d23bedbc68c7faac346ae"

def tree_digest(root: Path) -> str:
    result = hashlib.sha256()
    for entry in sorted(root.rglob("*")):
        if entry.is_symlink():
            raise ValueError("SDK input cannot contain symbolic links")
        if entry.is_file():
            content = entry.read_bytes()
            result.update(entry.relative_to(root).as_posix().encode() + b"\0")
            result.update(len(content).to_bytes(8, "big"))
            result.update(content)
    return result.hexdigest()

NATIVE_STREAM = '''#[cfg(not(target_family = "wasm"))]
pub(crate) async fn stream_mapped_raw_events<O>(
    response: Response,
    event_mapper: impl Fn(eventsource_stream::Event) -> Result<O, OpenAIError> + Send + 'static,
) -> crate::types::stream::StreamResponse<O>
where
    O: DeserializeOwned + std::marker::Send + 'static,
{
    // stt_tts patch: pull-driven transport; no detached producer or hidden queue.
    // Cap total input before feeding the SSE parser, including unterminated SSE.
    let mut received = 0_usize;
    let byte_stream = response.bytes_stream().map(move |result| {
        let bytes = result.map_err(std::io::Error::other)?;
        received = received.checked_add(bytes.len())
            .ok_or_else(|| std::io::Error::other("stream size limit"))?;
        if received > 512 * 1024 {
            return Err(std::io::Error::other("stream size limit"));
        }
        Ok(bytes)
    });
    let event_stream = Box::pin(eventsource_stream::EventStream::new(byte_stream));
    Box::pin(futures::stream::unfold(
        (event_stream, event_mapper, false),
        |(mut event_stream, event_mapper, terminated)| async move {
            if terminated { return None; }
            loop {
                let event = match event_stream.next().await {
                    Some(Ok(event)) => event,
                    Some(Err(_)) => return Some((
                        Err(OpenAIError::StreamError(Box::new(
                            StreamError::EventStream("stream transport failed".into()),
                        ))),
                        (event_stream, event_mapper, true),
                    )),
                    None => return None,
                };
                if event.data == "[DONE]" { return None; }
                if event.event == "keepalive" { continue; }
                let response = event_mapper(event);
                let terminated = response.is_err();
                return Some((response, (event_stream, event_mapper, terminated)));
            }
        },
    ))
}

'''

ERROR_RESPONSE = '''async fn read_error_response(response: Response) -> OpenAIError {
    // stt_tts patch: bound provider error bodies and preserve HTTP status even
    // when the response is HTML or malformed JSON. Never log provider bodies.
    let status = response.status();
    let mut stream = response.bytes_stream();
    let mut body = Vec::new();
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_millis(50);
    loop {
        let chunk = match tokio::time::timeout_at(deadline, stream.next()).await {
            Ok(Some(Ok(value))) => value,
            Ok(None) => break,
            _ => { body.clear(); break; }
        };
        if body.len().saturating_add(chunk.len()) > 16 * 1024 {
            body.clear();
            break;
        }
        body.extend_from_slice(&chunk);
    }
    let mut error = match serde_json::from_slice::<WrappedError>(&body) {
        Ok(wrapped) => wrapped.error,
        Err(_) => ApiError {
            message: String::new(), r#type: None, param: None, code: None,
            misalignment: None,
        },
    };
    error.message = "provider request failed".into();
    error.param = None;
    OpenAIError::ApiError(ApiErrorResponse { status_code: status, api_error: error })
}

'''

DESERIALIZATION = '''pub(crate) fn map_deserialization_error(_e: serde_json::Error, _bytes: &[u8]) -> OpenAIError {
    // stt_tts patch: response content must never enter tracing or error messages.
    let safe = serde_json::Error::io(std::io::Error::other("invalid provider response"));
    OpenAIError::JSONDeserialize(safe, "[redacted]".into())
}
'''

def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("upstream", type=Path)
    options = parser.parse_args()
    upstream = options.upstream.resolve(strict=True)
    if tree_digest(upstream) != EXPECTED:
        raise SystemExit("Input differs from reviewed async-openai 0.42.0 crate distribution")
    package = Path(__file__).resolve().parents[1]
    destination = package / "native/vendor/async-openai"
    if destination.exists():
        raise SystemExit("Destination exists; compare it or remove it explicitly before preparation")
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(upstream, destination)
    changes: list[str] = []
    for relative in ("src/client.rs", "src/error.rs"):
        source = (destination / relative).read_text()
        revised = source
        if relative == "src/client.rs":
            begin = revised.index("#[cfg(not(target_family = \"wasm\"))]\npub(crate) async fn stream_mapped_raw_events<O>(")
            end = revised.index("#[cfg(all(test, feature = \"middleware\", not(target_family = \"wasm\")))]", begin)
            revised = revised[:begin] + NATIVE_STREAM + revised[end:]
            begin = revised.index("async fn read_error_response(response: Response) -> OpenAIError {")
            end = revised.index("/// Request which responds with SSE.", begin)
            revised = revised[:begin] + ERROR_RESPONSE + revised[end:]
        else:
            begin = revised.index("pub(crate) fn map_deserialization_error(")
            revised = revised[:begin] + DESERIALIZATION
        (destination / relative).write_text(revised)
        changes.extend(difflib.unified_diff(source.splitlines(keepends=True), revised.splitlines(keepends=True), fromfile="a/" + relative, tofile="b/" + relative))
    patch = package / "native/patches/async-openai-0.42.0-stt-tts.patch"
    patch.parent.mkdir(parents=True, exist_ok=True)
    patch.write_text("".join(changes))
    (package / "native/patches/source-digests.txt").write_text(
        f"upstream-tree-sha256 {EXPECTED}\npatched-tree-sha256 {tree_digest(destination)}\n"
    )
    print("Prepared reviewed SDK source and exact diff; Rust checks remain required.")

if __name__ == "__main__":
    main()
