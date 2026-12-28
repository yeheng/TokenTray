use super::*;
use std::sync::OnceLock;
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};

pub(super) static APP: OnceLock<AppHandle> = OnceLock::new();
type Native = extern "C" fn(*const c_char) -> *mut c_char;
type Cookie = tauri::webview::Cookie<'static>;

async fn native_call(app: &AppHandle, input: Value) -> Result<String, String> {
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

fn login_target(app: &AppHandle, id: &str) -> Option<(url::Url, String, Vec<(String, String)>)> {
    let state = app.state::<Arc<Mutex<State>>>();
    let guard = state.lock().unwrap();
    let meta = &guard.scripts.get(id)?.meta;
    let url = url::Url::parse(&meta.login.as_ref()?.url).ok()?;
    if url.scheme() != "https" {
        return None;
    }
    let title = guard
        .accounts
        .iter()
        .flat_map(|account| account.sources.iter())
        .find(|source| source.id == id)
        .map(|source| source.label.clone())
        .unwrap_or_else(|| meta.name.clone());
    Some((url, title, meta.cookie_declarations()))
}

fn cookie_to_session(cookie: &Cookie) -> Option<session::Cookie> {
    Some(session::Cookie {
        name: cookie.name().to_string(),
        value: cookie.value().to_string(),
        domain: cookie.domain()?.to_string(),
        path: cookie.path().unwrap_or("/").to_string(),
        secure: cookie.secure().unwrap_or(false),
        http_only: cookie.http_only().unwrap_or(false),
        expires_at: cookie
            .expires_datetime()
            .map(|t| t.unix_timestamp().saturating_mul(1000)),
    })
}

fn ready_session(
    cookies: &[Cookie],
    declared: &[(String, String)],
    now_ms: i64,
) -> Option<Vec<session::Cookie>> {
    let converted = cookies.iter().filter_map(cookie_to_session).collect();
    let valid = session::validate(converted, declared, now_ms).ok()?;
    (!valid.is_empty()).then_some(valid)
}

async fn open_login(
    app: AppHandle,
    id: String,
    url: url::Url,
    title: String,
    declared: Vec<(String, String)>,
) -> Result<String, String> {
    let label = format!("login-{id}");
    if let Some(window) = app.get_webview_window(&label) {
        window.set_focus().map_err(|_| "无法显示登录窗口")?;
        return Ok("{}".into());
    }
    let window = WebviewWindowBuilder::new(&app, &label, WebviewUrl::External(url))
        .title(title)
        .inner_size(960.0, 680.0)
        .center()
        .incognito(true)
        .build()
        .map_err(|_| "无法打开登录页面")?;
    let _ = window.set_focus();
    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_millis(800)).await;
            let Some(window) = app.get_webview_window(&label) else {
                return;
            };
            let Ok(cookies) = window.cookies() else {
                continue;
            };
            let Some(valid) = ready_session(&cookies, &declared, now()) else {
                continue;
            };
            let Ok(cookies) = serde_json::to_string(&valid) else {
                return;
            };
            let request = json!({"op": "acceptSession", "id": id, "cookies": cookies});
            let accepted = native_call(&app, request).await.is_ok_and(|reply| {
                serde_json::from_str::<Value>(&reply).is_ok_and(|v| v.get("error").is_none())
            });
            if accepted {
                let _ = window.close();
                return;
            }
        }
    });
    Ok("{}".into())
}

#[tauri::command]
async fn action(app: AppHandle, input: Value) -> Result<String, String> {
    if input.get("op").and_then(Value::as_str) == Some("connect") {
        let id = input.get("id").and_then(Value::as_str).ok_or("无效来源")?;
        let (url, title, declared) = login_target(&app, id).ok_or("该来源不支持网页登录")?;
        return open_login(app, id.to_string(), url, title, declared).await;
    }
    native_call(&app, input).await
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
        .invoke_handler(tauri::generate_handler![
            action,
            usage_report,
            crate::tray_panel::panel_layout,
            crate::tray_panel::dismiss
        ])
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

#[cfg(test)]
mod tests {
    use super::*;

    fn cursor_cookie() -> Cookie {
        Cookie::parse("WorkosCursorSessionToken=tok; Domain=.cursor.com; Path=/; Secure; HttpOnly")
            .unwrap()
    }

    #[test]
    fn ready_session_keeps_only_declared_cookies() {
        let declared = vec![(
            "WorkosCursorSessionToken".to_string(),
            "cursor.com".to_string(),
        )];
        let mut unrelated = cursor_cookie();
        unrelated.set_name("other");
        let mut wrong_domain = cursor_cookie();
        wrong_domain.set_domain("example.com");
        let valid =
            ready_session(&[cursor_cookie(), unrelated, wrong_domain], &declared, 1).unwrap();
        assert_eq!(valid.len(), 1);
        assert_eq!(valid[0].name, "WorkosCursorSessionToken");
        assert_eq!(valid[0].domain, "cursor.com");
        assert_eq!(valid[0].value, "tok");
        assert!(valid[0].secure && valid[0].http_only);
    }

    #[test]
    fn ready_session_waits_without_session_cookie() {
        let declared = vec![(
            "WorkosCursorSessionToken".to_string(),
            "cursor.com".to_string(),
        )];
        assert!(ready_session(&[], &declared, 1).is_none());
        let mut other = cursor_cookie();
        other.set_name("other");
        assert!(ready_session(&[other], &declared, 1).is_none());
    }
}
