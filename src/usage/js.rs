use crate::script::{ScriptError, WALL_CLOCK};
use rquickjs::{Context, Function, Module, Persistent, Runtime, Value as JsValue};
use serde_json::Value;
use std::{
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Instant,
};

const MEMORY_LIMIT: usize = 16 * 1024 * 1024;
const STACK_LIMIT: usize = 512 * 1024;
const MAX_STATE: usize = 8192;
const PRELUDE: &str = include_str!("../../scripts/usage/common.js");

pub(super) struct Decoder {
    // Field order matters: JS values must be dropped before the runtime.
    function: Persistent<Function<'static>>,
    context: Context,
    base: Instant,
    deadline: Arc<AtomicU64>,
    _runtime: Runtime,
}

impl Decoder {
    pub(super) fn new(source: &str, now: i64) -> Result<Self, ScriptError> {
        let runtime = Runtime::new().map_err(|_| ScriptError)?;
        runtime.set_memory_limit(MEMORY_LIMIT);
        runtime.set_max_stack_size(STACK_LIMIT);
        let base = Instant::now();
        let limit = WALL_CLOCK.as_nanos() as u64;
        let deadline = Arc::new(AtomicU64::new(limit));
        let shared = deadline.clone();
        runtime.set_interrupt_handler(Some(Box::new(move || {
            base.elapsed().as_nanos() as u64 >= shared.load(Ordering::Relaxed)
        })));
        let context = Context::full(&runtime).map_err(|_| ScriptError)?;
        let function = context
            .with(|ctx| -> rquickjs::Result<Persistent<Function<'static>>> {
                ctx.eval::<(), _>(format!("Date.now = () => {now};"))?;
                let module = Module::declare(ctx.clone(), "usage.js", format!("{PRELUDE}\n{source}"))?;
                let (module, promise) = module.eval()?;
                promise.finish::<()>()?;
                let namespace = module.namespace()?;
                let function: Function = namespace.get("decode")?;
                Ok(Persistent::save(&ctx, function))
            })
            .map_err(|_| ScriptError)?;
        Ok(Self {
            function,
            context,
            base,
            deadline,
            _runtime: runtime,
        })
    }

    pub(super) fn decode(
        &self,
        state: &Value,
        row: &Value,
        context: &Value,
    ) -> Result<(Value, Option<Value>), ScriptError> {
        self.deadline.store(
            self.base.elapsed().as_nanos() as u64 + WALL_CLOCK.as_nanos() as u64,
            Ordering::Relaxed,
        );
        let text = self
            .context
            .with(|ctx| -> rquickjs::Result<Option<String>> {
                let function = self.function.clone().restore(&ctx)?;
                let state: JsValue = ctx.json_parse(state.to_string())?;
                let row: JsValue = ctx.json_parse(row.to_string())?;
                let context: JsValue = ctx.json_parse(context.to_string())?;
                let result: JsValue = function.call((state, row, context))?;
                match ctx.json_stringify(result)? {
                    Some(text) => Ok(Some(text.to_string()?)),
                    None => Ok(None),
                }
            })
            .map_err(|_| ScriptError)?;
        let text = text.ok_or(ScriptError)?;
        let value: Value = serde_json::from_str(&text).map_err(|_| ScriptError)?;
        let object = value.as_object().ok_or(ScriptError)?;
        let state = object
            .get("state")
            .filter(|value| value.is_object())
            .cloned()
            .ok_or(ScriptError)?;
        if serde_json::to_string(&state)
            .map_err(|_| ScriptError)?
            .len()
            > MAX_STATE
        {
            return Err(ScriptError);
        }
        let event = match object.get("event") {
            None | Some(Value::Null) => None,
            Some(value) => Some(value.clone()),
        };
        Ok((state, event))
    }
}
