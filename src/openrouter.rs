use crate::model::{Health, Measure, Observation};
use reqwest::{Client, StatusCode, redirect};
use rust_decimal::Decimal;
use serde::Deserialize;
use std::time::Duration;

#[derive(Deserialize)]
struct Response {
    data: Credits,
}

#[derive(Deserialize)]
struct Credits {
    #[serde(with = "rust_decimal::serde::arbitrary_precision")]
    total_credits: Decimal,
    #[serde(with = "rust_decimal::serde::arbitrary_precision")]
    total_usage: Decimal,
}

pub fn parse(bytes: &[u8], now: i64) -> Result<Observation, Health> {
    let data = serde_json::from_slice::<Response>(bytes)
        .map_err(|_| Health::SchemaChanged)?
        .data;
    if data.total_usage.is_sign_negative() {
        return Err(Health::SchemaChanged);
    }
    let amount = data
        .total_credits
        .checked_sub(data.total_usage)
        .ok_or(Health::SchemaChanged)?;
    Ok(Observation {
        measures: vec![Measure::Credit {
            id: "credit".into(),
            title: "可用余额".into(),
            amount,
            currency: "USD".into(),
            observed_at: now,
            confidence: "derived",
        }],
    })
}

pub async fn query(key: String) -> Result<Observation, Health> {
    let client = Client::builder()
        .https_only(true)
        .redirect(redirect::Policy::none())
        .timeout(Duration::from_secs(12))
        .build()
        .map_err(|_| Health::NetworkError)?;
    let mut res = client
        .get("https://openrouter.ai/api/v1/credits")
        .bearer_auth(key)
        .send()
        .await
        .map_err(|_| Health::NetworkError)?;
    match res.status() {
        StatusCode::OK => {}
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => return Err(Health::AuthRequired),
        StatusCode::TOO_MANY_REQUESTS => return Err(Health::RateLimited),
        _ => return Err(Health::NetworkError),
    }
    let mut body = vec![];
    while let Some(chunk) = res.chunk().await.map_err(|_| Health::NetworkError)? {
        if body.len() + chunk.len() > 2 * 1024 * 1024 {
            return Err(Health::SchemaChanged);
        }
        body.extend_from_slice(&chunk);
    }
    parse(&body, crate::now())
}
