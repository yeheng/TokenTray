use super::*;
use std::sync::{
    OnceLock,
    atomic::{AtomicU64, Ordering},
};
use tauri::{AppHandle, Emitter, Manager, WebviewWindowBuilder, WindowEvent};

static APP: OnceLock<AppHandle> = OnceLock::new();
static GENERATION: AtomicU64 = AtomicU64::new(0);
type Native = extern "C" fn(*const c_char) -> *mut c_char;

#[tauri::command]
async fn action(app: AppHandle, input: Value) -> Result<String, String> {
    let native = *app.state::<Native>();
    let request = CString::new(input.to_string()).map_err(|_| "请求无效")?;
    let (tx, rx) = tokio::sync::oneshot::channel();
    app.run_on_main_thread(move || {
        let ptr = native(request.as_ptr());
        if !ptr.is_null() {
            let reply = unsafe { CStr::from_ptr(ptr) }
                .to_string_lossy()
                .into_owned();
            unsafe { libc::free(ptr.cast()) };
            let _ = tx.send(reply);
        }
    })
    .map_err(|_| "无法连接菜单栏")?;
    rx.await.map_err(|_| "服务未就绪".into())
}

#[tauri::command]
async fn usage_report(app: AppHandle, prices: Value) -> Result<Value, String> {
    let prices = pricing::configured(prices.to_string().as_bytes()).ok_or("模型价格无效")?;
    let state = app.state::<Arc<Mutex<State>>>();
    let histories = state.lock().unwrap().usage.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let time = now();
        json!({"generated_at": time, "agent_usage": usage::view(&histories, time, &prices),
               "builtin_prices": &*pricing::BUILTINS})
    })
    .await
    .map_err(|_| "无法汇总用量".into())
}

#[unsafe(no_mangle)]
extern "C" fn tm_valid_prices(data: *const c_char) -> bool {
    !data.is_null() && pricing::configured(unsafe { CStr::from_ptr(data) }.to_bytes()).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn tm_changed() {
    if let Some(window) = APP.get().and_then(|app| app.get_webview_window("main"))
        && window.is_visible().unwrap_or(false)
    {
        let _ = window.emit("changed", ());
    }
}

fn open(app: &AppHandle) -> tauri::Result<()> {
    GENERATION.fetch_add(1, Ordering::Relaxed);
    if let Some(window) = app.get_webview_window("main") {
        window.unminimize()?;
        window.show()?;
        window.set_focus()?;
        return window.emit("shown", ());
    }
    let window = WebviewWindowBuilder::new(app, "main", tauri::WebviewUrl::default())
        .title("TokenTray")
        .inner_size(1120., 750.)
        .min_inner_size(760., 540.)
        .center()
        .disable_drag_drop_handler()
        .on_navigation(|url| url.scheme() == "tauri" && url.host_str() == Some("localhost"))
        .on_new_window(|_, _| tauri::webview::NewWindowResponse::Deny)
        .build()?;
    let handle = app.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::CloseRequested { api, .. } = event
            && let Some(window) = handle.get_webview_window("main")
            && window.hide().is_ok()
        {
            api.prevent_close();
            let _ = window.emit("hidden", ());
            let generation = GENERATION.load(Ordering::Relaxed);
            let app = handle.clone();
            tauri::async_runtime::spawn(async move {
                tokio::time::sleep(std::time::Duration::from_secs(30)).await;
                let _ = app.clone().run_on_main_thread(move || {
                    if GENERATION.load(Ordering::Relaxed) == generation
                        && let Some(window) = app.get_webview_window("main")
                        && !window.is_visible().unwrap_or(true)
                    {
                        let _ = window.destroy();
                    }
                });
            });
        }
    });
    window.set_focus()
}

#[unsafe(no_mangle)]
extern "C" fn tm_show() -> bool {
    APP.get().is_some_and(|app| {
        open(app)
            .map_err(|err| eprintln!("TokenTray: {err}"))
            .is_ok()
    })
}

#[unsafe(no_mangle)]
extern "C" fn tm_quit() {
    if let Some(app) = APP.get() {
        app.exit(0);
    }
}

#[unsafe(no_mangle)]
extern "C" fn tm_run(engine: &Engine, start: extern "C" fn(), native: Native) {
    tauri::async_runtime::set(engine.runtime.handle().clone());
    tauri::Builder::default()
        .manage(engine.state.clone())
        .manage(native)
        .invoke_handler(tauri::generate_handler![action, usage_report])
        .setup(move |app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);
            let _ = APP.set(app.handle().clone());
            start();
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("TokenTray startup failed")
        .run(|_, event| {
            if let tauri::RunEvent::ExitRequested {
                api, code: None, ..
            } = event
            {
                api.prevent_exit();
            }
        });
}
