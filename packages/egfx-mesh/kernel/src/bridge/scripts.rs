//! Single-source lazy bundle loader driven by `apps/egfx-browser/assets/manifest.json`.
//!
//! Eliminates duplicated script paths, version numbers, UMD wrappers, and
//! probe sentinels across Elisp, Python, and Rust.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub const EMBEDDED_ASSET_MANIFEST_JSON: &str =
    include_str!("../../../../../apps/egfx-browser/assets/manifest.json");

#[derive(Debug, Clone, Deserialize)]
pub struct AssetScriptSpec {
    pub path: String,
    pub global: String,
    #[serde(default)]
    pub wrap: Option<String>,
    #[serde(default)]
    pub version: Option<u32>,
    #[serde(default)]
    pub sentinel: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AssetManifest {
    #[serde(default)]
    pub fingerprint_files: Vec<String>,
    #[serde(default)]
    pub scripts: BTreeMap<String, AssetScriptSpec>,
}

impl AssetManifest {
    pub fn embedded() -> &'static AssetManifest {
        static EMBEDDED: OnceLock<AssetManifest> = OnceLock::new();
        EMBEDDED.get_or_init(|| {
            serde_json::from_str(EMBEDDED_ASSET_MANIFEST_JSON)
                .expect("invalid embedded apps/egfx-browser/assets/manifest.json")
        })
    }

    pub fn load(app_root: &Path) -> AssetManifest {
        let on_disk = app_root.join("assets").join("manifest.json");
        if let Ok(raw) = std::fs::read_to_string(on_disk) {
            if let Ok(parsed) = serde_json::from_str::<AssetManifest>(&raw) {
                if !parsed.scripts.is_empty() {
                    return parsed;
                }
            }
        }
        Self::embedded().clone()
    }

    pub fn spec(&self, id: &str) -> &AssetScriptSpec {
        self.scripts
            .get(id)
            .or_else(|| Self::embedded().scripts.get(id))
            .unwrap_or_else(|| panic!("missing script `{id}` in assets/manifest.json"))
    }
}

fn wrap_guarded_script(spec: &AssetScriptSpec, raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    if spec.wrap.as_deref() == Some("umd") {
        return format!(
            "if(!window.{g}){{(function(define,module,exports){{\n{raw}\n}}).call(window,void 0,void 0,void 0);}}\n",
            g = spec.global
        );
    }
    if let Some(ver) = spec.version {
        return format!(
            "if(!window.{g}||window.{g}.version!=={ver}){{\n{raw}\n}}\n",
            g = spec.global
        );
    }
    format!("{raw}\n")
}

fn missing_check_expr(spec: &AssetScriptSpec) -> String {
    match spec.version {
        Some(ver) => format!("!window.{g}||window.{g}.version!=={ver}", g = spec.global),
        None => format!("!window.{g}", g = spec.global),
    }
}

pub struct IoScriptBundle {
    app_root: PathBuf,
    manifest: OnceLock<AssetManifest>,
    io_bus_js: OnceLock<String>,
    full_clip_and_bus_js: OnceLock<String>,
}

impl IoScriptBundle {
    pub fn new(app_root: impl AsRef<Path>) -> Self {
        Self {
            app_root: app_root.as_ref().to_path_buf(),
            manifest: OnceLock::new(),
            io_bus_js: OnceLock::new(),
            full_clip_and_bus_js: OnceLock::new(),
        }
    }

    pub fn manifest(&self) -> &AssetManifest {
        self.manifest
            .get_or_init(|| AssetManifest::load(&self.app_root))
    }

    pub fn io_bus_sentinel(&self) -> &str {
        self.manifest()
            .spec("io-bus")
            .sentinel
            .as_deref()
            .unwrap_or_default()
    }

    pub fn clip_sentinel(&self) -> &str {
        self.manifest()
            .spec("clip-engine")
            .sentinel
            .as_deref()
            .unwrap_or_default()
    }

    pub fn io_bus_only(&self) -> &str {
        self.io_bus_js.get_or_init(|| {
            let spec = self.manifest().spec("io-bus");
            let raw = std::fs::read_to_string(self.app_root.join(&spec.path)).unwrap_or_default();
            wrap_guarded_script(spec, &raw)
        })
    }

    pub fn full_bundle(&self) -> &str {
        self.full_clip_and_bus_js.get_or_init(|| {
            let m = self.manifest();
            let df_spec = m.spec("defuddle");
            let ce_spec = m.spec("clip-engine");
            let raw_df =
                std::fs::read_to_string(self.app_root.join(&df_spec.path)).unwrap_or_default();
            let raw_ce =
                std::fs::read_to_string(self.app_root.join(&ce_spec.path)).unwrap_or_default();
            let guarded_bus = self.io_bus_only();

            let mut out =
                String::with_capacity(raw_df.len() + raw_ce.len() + guarded_bus.len() + 256);
            out.push_str(&wrap_guarded_script(df_spec, &raw_df));
            out.push_str(&wrap_guarded_script(ce_spec, &raw_ce));
            out.push_str(guarded_bus);
            out
        })
    }

    /// Build a fast probe expression returning the manifest sentinel when
    /// `io-bus` (or `clip-engine` when `require_clip_engine` is true) is absent
    /// or has an outdated `.version`.
    pub fn fast_call(&self, expr_using_bus: &str, require_clip_engine: bool) -> String {
        Self::build_fast_call_with_manifest(self.manifest(), expr_using_bus, require_clip_engine)
    }

    pub fn build_fast_call(expr_using_bus: &str, require_clip_engine: bool) -> String {
        Self::build_fast_call_with_manifest(
            AssetManifest::embedded(),
            expr_using_bus,
            require_clip_engine,
        )
    }

    fn build_fast_call_with_manifest(
        manifest: &AssetManifest,
        expr_using_bus: &str,
        require_clip_engine: bool,
    ) -> String {
        let bus = manifest.spec("io-bus");
        let bus_miss = missing_check_expr(bus);
        let bus_sent = bus.sentinel.as_deref().unwrap_or_default();
        if require_clip_engine {
            let clip = manifest.spec("clip-engine");
            let clip_miss = missing_check_expr(clip);
            let clip_sent = clip.sentinel.as_deref().unwrap_or_default();
            format!(
                "(function(){{if({bus_miss})return '{bus_sent}';if({clip_miss})return '{clip_sent}';return {expr_using_bus};}})()"
            )
        } else {
            format!(
                "(function(){{if({bus_miss})return '{bus_sent}';return {expr_using_bus};}})()"
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{AssetManifest, IoScriptBundle};

    #[test]
    fn embedded_manifest_drives_fast_call_and_version_guards() {
        let m = AssetManifest::embedded();
        assert_eq!(m.spec("clip-engine").version, Some(4));
        assert_eq!(m.spec("io-bus").version, Some(2));
        assert_eq!(m.spec("caret-engine").version, Some(2));
        let fast = IoScriptBundle::build_fast_call("window.__egfxIoBus.docOut()", true);
        assert!(fast.contains("window.__egfxIoBus.version!==2"));
        assert!(fast.contains("window.__egfxClipEngine.version!==4"));
    }
}
