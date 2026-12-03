//! Axum production baseline. HTML responses are the exact bytes produced by
//! Norsa's production server (captured in benchmarks/fixtures), so every stack
//! transfers an identical payload. The dynamic route substitutes the path
//! parameter; the query route computes n*n at request time.

use axum::body::Body;
use axum::extract::{Path, RawQuery};
use axum::http::{header, HeaderValue, StatusCode};
use axum::response::Response;
use axum::routing::get;
use axum::Router;

static INDEX_HTML: &[u8] = include_bytes!("../fixtures/index.html");
static USER_HTML: &[u8] = include_bytes!("../fixtures/user-123.html");

fn response(body: Vec<u8>, content_type: &'static str, cache_control: &'static str) -> Response {
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, HeaderValue::from_static(content_type))
        .header(header::CACHE_CONTROL, HeaderValue::from_static(cache_control))
        .header(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"))
        .body(Body::from(body))
        .unwrap()
}

async fn root() -> Response {
    response(INDEX_HTML.to_vec(), "text/html; charset=utf-8", "no-cache")
}

async fn user(Path(id): Path<String>) -> Response {
    let body = String::from_utf8_lossy(USER_HTML).replace("123", &id);
    response(body.into_bytes(), "text/html; charset=utf-8", "no-store")
}

fn query_value(raw: Option<String>, key: &str) -> Option<String> {
    let raw = raw?;
    raw.split('&').find_map(|part| {
        let (name, value) = part.split_once('=')?;
        if name == key {
            Some(value.to_string())
        } else {
            None
        }
    })
}

async fn query(RawQuery(raw): RawQuery) -> Response {
    let n = query_value(raw, "n")
        .and_then(|value| value.parse::<i64>().ok())
        .unwrap_or(0);
    // Match Norsa's extensionless public/ file content type exactly.
    response(
        format!("{{\"n\":{n},\"value\":{}}}", n * n).into_bytes(),
        "application/octet-stream",
        "public, max-age=86400",
    )
}

#[tokio::main(flavor = "multi_thread")]
async fn main() {
    let port: u16 = std::env::args()
        .nth(1)
        .and_then(|arg| arg.parse().ok())
        .unwrap_or(9107);
    let app = Router::new()
        .route("/", get(root))
        .route("/user/{id}", get(user))
        .route("/query", get(query));
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port))
        .await
        .unwrap();
    println!("rust server — http://127.0.0.1:{port}");
    axum::serve(listener, app).await.unwrap();
}
