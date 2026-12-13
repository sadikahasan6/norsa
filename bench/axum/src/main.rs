use axum::{response::Html, routing::get, Router};
use std::net::SocketAddr;

async fn plaintext() -> &'static str {
    "Hello, World!"
}

async fn html() -> Html<String> {
    let mut s = String::from(
        "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"UTF-8\"><title>Benchmark</title></head><body><ul>",
    );
    for i in 1..=10 {
        s.push_str(&format!("<li>Item {}</li>", i));
    }
    s.push_str("</ul></body></html>");
    Html(s)
}

#[tokio::main]
async fn main() {
    let app = Router::new()
        .route("/plaintext", get(plaintext))
        .route("/html", get(html));
    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(18103);
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let listener = tokio::net::TcpListener::bind(addr).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
