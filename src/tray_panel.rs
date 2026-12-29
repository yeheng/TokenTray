use super::desktop::APP;
use std::{
    ffi::c_void,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
use tauri::{
    AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewWindow, WebviewWindowBuilder,
    WindowEvent,
};

// Logical points relative to the top left of the primary display.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TrayAnchor {
    center: f64,
    top: f64,
    left: f64,
    right: f64,
    bottom: f64,
}

impl TrayAnchor {
    fn frame(self, width: f64, height: f64) -> (LogicalPosition<f64>, LogicalSize<f64>) {
        let width = width.min(self.right - self.left);
        let height = height.min(self.bottom - self.top);
        let x = (self.center - width / 2.)
            .round()
            .max(self.left)
            .min(self.right - width);
        (
            LogicalPosition::new(x, self.top),
            LogicalSize::new(width, height),
        )
    }
}

#[derive(serde::Deserialize, Default, Clone, Copy)]
#[serde(rename_all = "lowercase")]
pub enum Page {
    #[default]
    Overview,
    Accounts,
    Settings,
    Usage,
    Prices,
}

#[derive(Default)]
struct Panel {
    anchor: TrayAnchor,
    page: Page,
    height: u32,
    pending: bool,
    generation: u64,
    blurred: Option<Instant>,
}

impl Panel {
    fn frame(&self) -> (LogicalPosition<f64>, LogicalSize<f64>) {
        match self.page {
            Page::Usage => self.anchor.frame(1060., 640.),
            Page::Prices => self.anchor.frame(860., 620.),
            _ => self.anchor.frame(380., f64::from(self.height.max(180))),
        }
    }
}

static PANEL: LazyLock<Mutex<Panel>> = LazyLock::new(Mutex::default);

fn place(window: &WebviewWindow) -> tauri::Result<()> {
    let (position, size) = PANEL.lock().unwrap().frame();
    window.set_size(size)?;
    window.set_position(position)?;
    if std::mem::take(&mut PANEL.lock().unwrap().pending) {
        window.show()?;
        window.set_focus()?;
        window.emit("shown", ())?;
    }
    Ok(())
}

#[tauri::command]
pub fn panel_layout(window: WebviewWindow, page: Page, height: u32) -> tauri::Result<()> {
    {
        let mut panel = PANEL.lock().unwrap();
        let previous = panel.frame();
        panel.page = page;
        panel.height = height;
        if !panel.pending && previous == panel.frame() {
            return Ok(());
        }
    }
    place(&window)
}

fn later(window: &WebviewWindow, delay: Duration, generation: u64, task: fn(WebviewWindow)) {
    let app = window.app_handle().clone();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(delay).await;
        let _ = app.clone().run_on_main_thread(move || {
            if PANEL.lock().unwrap().generation == generation
                && let Some(window) = app.get_webview_window("main")
            {
                task(window);
            }
        });
    });
}

fn hide(window: &WebviewWindow, blur: bool) -> tauri::Result<()> {
    let visible = window.is_visible()?;
    let generation = {
        let mut panel = PANEL.lock().unwrap();
        if !visible && !panel.pending {
            return Ok(());
        }
        panel.pending = false;
        panel.generation += 1;
        panel.blurred = blur.then(Instant::now);
        panel.generation
    };
    window.hide()?;
    later(window, Duration::from_secs(30), generation, |window| {
        if !window.is_visible().unwrap_or(true) {
            let _ = window.destroy();
        }
    });
    window.emit("hidden", ())
}

#[tauri::command]
pub fn dismiss(window: WebviewWindow) -> tauri::Result<()> {
    hide(&window, false)
}

#[unsafe(no_mangle)]
extern "C" fn tm_hide(blur: bool) {
    if let Some(window) = APP.get().and_then(|app| app.get_webview_window("main")) {
        let _ = hide(&window, blur);
    }
}

fn open(
    app: &AppHandle,
    anchor: TrayAnchor,
    toggle: bool,
    init: extern "C" fn(*mut c_void),
    blur: extern "C" fn(),
) -> tauri::Result<()> {
    let existing = app.get_webview_window("main");
    if toggle && let Some(window) = &existing {
        if window.is_visible()? || PANEL.lock().unwrap().pending {
            return hide(window, false);
        }
        // macOS may deliver focus loss before mouse-up on the tray icon.
        if PANEL
            .lock()
            .unwrap()
            .blurred
            .take()
            .is_some_and(|t| t.elapsed() < Duration::from_millis(300))
        {
            return Ok(());
        }
    }
    let generation = {
        let mut panel = PANEL.lock().unwrap();
        panel.anchor = anchor;
        panel.pending = true;
        panel.blurred = None;
        panel.generation += 1;
        if existing.is_none() {
            panel.page = Page::Overview;
            panel.height = 520;
        }
        panel.generation
    };
    if let Some(window) = existing {
        return place(&window);
    }
    let (pos, size) = anchor.frame(380., 520.);
    let window = WebviewWindowBuilder::new(app, "main", tauri::WebviewUrl::default())
        .title("TokenTray")
        .decorations(false)
        .resizable(false)
        .minimizable(false)
        .maximizable(false)
        .always_on_top(true)
        .visible_on_all_workspaces(true)
        .skip_taskbar(true)
        .shadow(true)
        .visible(false)
        .focused(false)
        .position(pos.x, pos.y)
        .inner_size(size.width, size.height)
        .disable_drag_drop_handler()
        .on_navigation(|url| url.scheme() == "tauri" && url.host_str() == Some("localhost"))
        .on_new_window(|_, _| tauri::webview::NewWindowResponse::Deny)
        .build()?;
    #[cfg(target_os = "macos")]
    init(window.ns_window()?);
    window.on_window_event(move |event| match event {
        WindowEvent::Focused(false) => blur(),
        WindowEvent::CloseRequested { api, .. } => {
            api.prevent_close();
            tm_hide(false);
        }
        _ => (),
    });
    // First paint normally follows Vue's measurement. Keep the panel usable if it is late.
    later(&window, Duration::from_millis(600), generation, |window| {
        if PANEL.lock().unwrap().pending {
            let _ = place(&window);
        }
    });
    Ok(())
}

#[unsafe(no_mangle)]
extern "C" fn tm_show(
    anchor: TrayAnchor,
    toggle: bool,
    init: extern "C" fn(*mut c_void),
    blur: extern "C" fn(),
) -> bool {
    APP.get().is_some_and(|app| {
        open(app, anchor, toggle, init, blur)
            .map_err(|e| eprintln!("TokenTray: {e}"))
            .is_ok()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stays_below_icon_and_inside_its_display() {
        let anchor = TrayAnchor {
            center: -520.,
            top: 36.,
            left: -1200.,
            right: -8.,
            bottom: 624.,
        };
        let (p, s) = anchor.frame(340., 420.);
        assert_eq!((p.x, p.y, s.width, s.height), (-690., 36., 340., 420.));
        let (p, s) = anchor.frame(1060., 640.);
        assert_eq!((p.x, p.y, s.height), (-1068., 36., 588.));
        let edge = TrayAnchor {
            center: -1192.,
            right: -500.,
            ..anchor
        };
        let (p, s) = edge.frame(1060., 640.);
        assert_eq!((p.x, s.width), (-1200., 700.));
        let mut panel = PANEL.lock().unwrap();
        panel.anchor = anchor;
        panel.page = Page::Overview;
        panel.height = 900;
        let (_, s) = panel.frame();
        assert_eq!((s.width, s.height), (380., 588.));
        panel.height = 554;
        let (_, s) = panel.frame();
        assert_eq!(s.height, 554.);
    }
}
