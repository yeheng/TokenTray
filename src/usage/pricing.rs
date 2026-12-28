use super::*;
use std::sync::LazyLock;

pub(super) const AS_OF: &str = "2026-12-25";

// Ticks per token (USD 10^-10). Null means unsupported, zero is explicitly free.
type Rates = [Option<u32>; 5];
#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Price {
    standard: Rates,
    long: Option<Rates>,
}
pub type Prices = HashMap<String, Price>;

// Standard API rates in USD thousandths per million.
// https://developers.openai.com/api/docs/pricing
// https://platform.claude.com/docs/en/about-claude/pricing
pub static BUILTINS: LazyLock<Prices> = LazyLock::new(|| {
    let mut prices = Prices::new();
    let ticks = |rates: [u32; 5]| rates.map(|n| (n > 0).then_some(n * 10));
    let mut add = |names: &[&str], standard, long: Option<[u32; 5]>| {
        let price = Price {
            standard: ticks(standard),
            long: long.map(ticks),
        };
        for name in names {
            prices.insert((*name).to_owned(), price.clone());
        }
    };
    add(
        &["gpt-6.3-astra", "gpt-6.2-astra"],
        [8000, 400, 40000, 10000, 0],
        Some([16000, 800, 60000, 20000, 0]),
    );
    add(
        &["gpt-6-astra"],
        [10000, 1000, 50000, 12500, 0],
        Some([20000, 2000, 75000, 25000, 0]),
    );
    add(
        &["gpt-5.6-sol"],
        [5000, 500, 30000, 6250, 0],
        Some([10000, 1000, 45000, 12500, 0]),
    );
    add(
        &["gpt-5.5"],
        [5000, 500, 30000, 0, 0],
        Some([10000, 1000, 45000, 0, 0]),
    );
    add(
        &["gpt-5.4"],
        [2500, 250, 15000, 0, 0],
        Some([5000, 500, 22500, 0, 0]),
    );
    add(&["gpt-5.4-mini"], [750, 75, 4500, 0, 0], None);
    add(
        &["gpt-5.3-codex", "gpt-5.2-codex"],
        [1750, 175, 14000, 0, 0],
        None,
    );
    add(&["gpt-5.1-codex"], [1250, 125, 10000, 0, 0], None);
    add(
        &["claude-opus-5-6", "claude-opus-5-5"],
        [4000, 200, 20000, 5000, 8000],
        None,
    );
    add(
        &["claude-sonnet-5-6", "claude-sonnet-5-5"],
        [2000, 100, 10000, 2500, 4000],
        None,
    );
    add(
        &[
            "claude-opus-5",
            "claude-opus-4-8",
            "claude-opus-4-7",
            "claude-opus-4-6",
            "claude-opus-4-5-20251101",
        ],
        [5000, 500, 25000, 6250, 10000],
        None,
    );
    add(
        &["claude-sonnet-4-6", "claude-sonnet-4-5-20250929"],
        [3000, 300, 15000, 3750, 6000],
        None,
    );
    add(
        &["claude-haiku-4-5-20251001"],
        [1000, 100, 5000, 1250, 2000],
        None,
    );
    prices
});

pub fn configured(bytes: &[u8]) -> Option<Prices> {
    let overrides: Prices = serde_json::from_slice(bytes).ok()?;
    let mut prices = BUILTINS.clone();
    for (name, price) in overrides {
        if name == "unknown"
            || model_name(Some(&name)) != name
            || price.standard.iter().all(Option::is_none)
            || price
                .long
                .is_some_and(|rates| rates.iter().all(Option::is_none))
        {
            return None;
        }
        prices.insert(name, price);
    }
    Some(prices)
}

pub(super) fn estimate(
    prices: &Prices,
    model: &str,
    parts: Parts,
    hour_writes: u64,
) -> Option<(u128, u128)> {
    let [input, cached, output, written] = parts;
    let price = prices.get(model)?;
    let rates = if input as u128 + cached as u128 + written as u128 > 272_000 {
        price.long.unwrap_or(price.standard)
    } else {
        price.standard
    };
    let counts = [
        input,
        cached,
        output,
        written.checked_sub(hour_writes)?,
        hour_writes,
    ];
    let mut costs = [0u128; 5];
    for (i, count) in counts.into_iter().enumerate() {
        if count > 0 {
            costs[i] = u128::from(count) * u128::from(rates[i]?);
        }
    }
    Some((costs.iter().sum(), costs[3] + costs[4]))
}

pub(super) fn usd(ticks: u128) -> String {
    format!("{}.{:010}", ticks / 10_000_000_000, ticks % 10_000_000_000)
}
