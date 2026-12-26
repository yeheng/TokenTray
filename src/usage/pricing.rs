use super::*;

pub(super) const AS_OF: &str = "2026-12-25";

// Standard API rates in USD thousandths per million. One tick is USD 10^-10 (Grok's native unit).
// https://developers.openai.com/api/docs/pricing
// https://platform.claude.com/docs/en/about-claude/pricing
pub(super) fn estimate(model: &str, parts: Parts, hour_writes: u64) -> Option<u128> {
    let [input, cached, output, written] = parts;
    let long = input as u128 + cached as u128 + written as u128 > 272_000;
    let rates: [u128; 5] = match model {
        "gpt-6.3-astra" | "gpt-6.2-astra" if long => [16000, 800, 60000, 20000, 0],
        "gpt-6.3-astra" | "gpt-6.2-astra" => [8000, 400, 40000, 10000, 0],
        "gpt-6-astra" if long => [20000, 2000, 75000, 25000, 0],
        "gpt-6-astra" => [10000, 1000, 50000, 12500, 0],
        "gpt-5.6-sol" if long => [10000, 1000, 45000, 12500, 0],
        "gpt-5.6-sol" => [5000, 500, 30000, 6250, 0],
        "gpt-5.5" if long => [10000, 1000, 45000, 0, 0],
        "gpt-5.5" => [5000, 500, 30000, 0, 0],
        "gpt-5.4" if long => [5000, 500, 22500, 0, 0],
        "gpt-5.4" => [2500, 250, 15000, 0, 0],
        "gpt-5.4-mini" => [750, 75, 4500, 0, 0],
        "gpt-5.3-codex" | "gpt-5.2-codex" => [1750, 175, 14000, 0, 0],
        "gpt-5.1-codex" => [1250, 125, 10000, 0, 0],
        "claude-opus-5-6" | "claude-opus-5-5" => [4000, 200, 20000, 5000, 8000],
        "claude-sonnet-5-6" | "claude-sonnet-5-5" => [2000, 100, 10000, 2500, 4000],
        "claude-opus-5"
        | "claude-opus-4-8"
        | "claude-opus-4-7"
        | "claude-opus-4-6"
        | "claude-opus-4-5-20251101" => [5000, 500, 25000, 6250, 10000],
        "claude-sonnet-4-6" | "claude-sonnet-4-5-20250929" => [3000, 300, 15000, 3750, 6000],
        "claude-haiku-4-5-20251001" => [1000, 100, 5000, 1250, 2000],
        _ => return None,
    };
    let counts = [
        input,
        cached,
        output,
        written.checked_sub(hour_writes)?,
        hour_writes,
    ];
    counts
        .into_iter()
        .zip(rates)
        .try_fold(0, |sum, (n, price)| {
            (price > 0 || n == 0).then_some(sum + n as u128 * price * 10)
        })
}

pub(super) fn usd(ticks: u128) -> String {
    format!("{}.{:010}", ticks / 10_000_000_000, ticks % 10_000_000_000)
}
