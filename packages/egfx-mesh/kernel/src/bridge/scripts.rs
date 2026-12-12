//! Lazy bundle loader for `assets/defuddle.js`, `assets/egfx-clip-engine.js`,
//! and `assets/egfx-io-bus.js`.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub const NEED_IO_BUS_SENTINEL: &str = "__EGFX_NEED_IO_BUS__";
pub const NEED_CLIP_SENTINEL: &str = "__EGFX_NEED_CLIP_ENGINE__";

pub struct IoScriptBundle {
    app_root: PathBuf,
    io_bus_js: OnceLock<String>,
    full_clip_and_bus_js: OnceLock<String>,
}

impl IoScriptBundle {
    pub fn new(app_root: impl AsRef<Path>) -> Self {
        Self {
            app_root: app_root.as_ref().to_path_buf(),
            io_bus_js: OnceLock::new(),
            full_clip_and_bus_js: OnceLock::new(),
        }
    }

    pub fn io_bus_only(&self) -> &str {
        self.io_bus_js.get_or_init(|| {
            let p = self.app_root.join("assets").join("egfx-io-bus.js");
            std::fs::read_to_string(p).unwrap_or_default()
        })
    }

    pub fn full_bundle(&self) -> &str {
        self.full_clip_and_bus_js.get_or_init(|| {
            let df_path = self.app_root.join("assets").join("defuddle.js");
            let ce_path = self.app_root.join("assets").join("egfx-clip-engine.js");
            let raw_df = std::fs::read_to_string(df_path).unwrap_or_default();
            let raw_ce = std::fs::read_to_string(ce_path).unwrap_or_default();
            let raw_bus = self.io_bus_only();

            let mut out = String::with_capacity(raw_df.len() + raw_ce.len() + raw_bus.len() + 256);
            if !raw_df.is_empty() {
                out.push_str(
                    "if(!window.Defuddle){(function(define,module,exports){\n",
                );
                out.push_str(&raw_df);
                out.push_str("\n}).call(window,void 0,void 0,void 0);}\n");
            }
            if !raw_ce.is_empty() {
                out.push_str(
                    "if(!window.__egfxClipEngine||window.__egfxClipEngine.version!==2){\n",
                );
                out.push_str(&raw_ce);
                out.push_str("\n}\n");
            }
            out.push_str(raw_bus);
            out.push('\n');
            out
        })
    }

    /// Build a fast probe expression that returns `NEED_IO_BUS_SENTINEL` if `egfx-io-bus.js`
    /// has not yet been injected into the target page.
    pub fn build_fast_call(expr_using_bus: &str, require_clip_engine: bool) -> String {
        if require_clip_engine {
            format!(
                "(function(){{if(!window.__egfxIoBus||window.__egfxIoBus.version!==1||!window.__egfxClipEngine)return '{NEED_CLIP_SENTINEL}';return {expr_using_bus};}})()"
            )
        } else {
            format!(
                "(function(){{if(!window.__egfxIoBus||window.__egfxIoBus.version!==1)return '{NEED_IO_BUS_SENTINEL}';return {expr_using_bus};}})()"
            )
        }
    }
}
