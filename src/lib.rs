mod archive;
pub mod files;
mod media;
mod templates;
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    fs,
    os::{macos::fs::MetadataExt, unix::fs::PermissionsExt},
    path::{Path, PathBuf},
    sync::{Condvar, Mutex, MutexGuard, OnceLock},
};

pub type NativeFn = unsafe extern "C" fn(*const std::ffi::c_char) -> *mut std::ffi::c_char;
pub static NATIVE: OnceLock<NativeFn> = OnceLock::new();

const MAX_CONCURRENT_HEAVY: usize = 3;

#[derive(Clone, Copy, PartialEq, Eq)]
struct FileFingerprint {
    dev: u64,
    ino: u64,
    mtime: i64,
    mtime_nsec: i64,
    size: u64,
}

impl FileFingerprint {
    fn of(m: &fs::Metadata) -> Self {
        Self {
            dev: m.st_dev(),
            ino: m.st_ino(),
            mtime: m.st_mtime(),
            mtime_nsec: m.st_mtime_nsec(),
            size: m.st_size(),
        }
    }
}

pub fn native(v: Value) -> Result<Value> {
    let Some(f) = NATIVE.get() else {
        bail!("此功能需要在「趁手」桌面应用中运行")
    };
    let text = std::ffi::CString::new(v.to_string())?;
    let p = unsafe { f(text.as_ptr()) };
    ensure!(!p.is_null(), "系统适配器未返回结果");
    let s = unsafe { std::ffi::CStr::from_ptr(p) }
        .to_string_lossy()
        .into_owned();
    unsafe { libc::free(p.cast()) };
    let v: Value = serde_json::from_str(&s)?;
    if let Some(e) = v["error"].as_str() {
        bail!("{e}")
    }
    Ok(v)
}

fn strv<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key].as_str().with_context(|| format!("缺少参数 {key}"))
}

fn paths(v: &Value) -> Result<Vec<PathBuf>> {
    let r = v["paths"]
        .as_array()
        .context("请先选择文件")?
        .iter()
        .map(|v| v.as_str().map(PathBuf::from).context("无效路径"))
        .collect::<Result<Vec<_>>>()?;
    files::validate_sources(&r)?;
    Ok(r)
}

fn out(p: PathBuf) -> Value {
    json!({"paths":[p]})
}

fn normalized_path(p: &Path) -> PathBuf {
    if let (Some(parent), Some(name)) = (p.parent(), p.file_name())
        && let Ok(canon_parent) = fs::canonicalize(parent)
    {
        return canon_parent.join(name);
    }
    fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

fn paths_overlap(a: &Path, b: &Path) -> bool {
    let na = normalized_path(a);
    let nb = normalized_path(b);
    na.starts_with(&nb) || nb.starts_with(&na)
}

struct HeavyPermit<'a> {
    limiter: &'a (Mutex<usize>, Condvar),
}

impl Drop for HeavyPermit<'_> {
    fn drop(&mut self) {
        let (lock, cvar) = self.limiter;
        let mut active = lock.lock().unwrap_or_else(|e| e.into_inner());
        *active = active.saturating_sub(1);
        cvar.notify_one();
    }
}

pub struct Engine {
    pub root: PathBuf,
    state_mutex: Mutex<()>,
    move_mutex: Mutex<()>,
    heavy_limiter: (Mutex<usize>, Condvar),
    config_cache: Mutex<Option<(FileFingerprint, Value)>>,
}

impl Engine {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root,
            state_mutex: Mutex::new(()),
            move_mutex: Mutex::new(()),
            heavy_limiter: (Mutex::new(0), Condvar::new()),
            config_cache: Mutex::new(None),
        }
    }

    fn acquire_state(&self) -> Result<(MutexGuard<'_, ()>, files::CrossProcessFileLock)> {
        let guard = self
            .state_mutex
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let flock = files::CrossProcessFileLock::acquire(&self.root.join("state.lock"))?;
        Ok((guard, flock))
    }

    fn acquire_move(&self) -> Result<(MutexGuard<'_, ()>, files::CrossProcessFileLock)> {
        let guard = self
            .move_mutex
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let flock = files::CrossProcessFileLock::acquire(&self.root.join("move.lock"))?;
        Ok((guard, flock))
    }

    fn acquire_heavy(&self) -> HeavyPermit<'_> {
        let (lock, cvar) = &self.heavy_limiter;
        let mut active = lock.lock().unwrap_or_else(|e| e.into_inner());
        while *active >= MAX_CONCURRENT_HEAVY {
            active = cvar.wait(active).unwrap_or_else(|e| e.into_inner());
        }
        *active += 1;
        HeavyPermit {
            limiter: &self.heavy_limiter,
        }
    }

    fn config_path(&self) -> PathBuf {
        self.root.join("config.json")
    }

    fn cut_path(&self) -> PathBuf {
        self.root.join("cut.json")
    }

    fn inflight_paste_path(&self) -> PathBuf {
        self.root.join("inflight_paste.json")
    }

    fn recovered_paste_path(&self) -> PathBuf {
        self.root.join("recovered_paste.json")
    }

    fn read(&self, name: &str, default: Value) -> Result<Value> {
        let p = self.root.join(name);
        if !p.exists() {
            return Ok(default);
        }
        Ok(serde_json::from_slice(&fs::read(p)?)?)
    }

    fn defaults(&self) -> Value {
        let h = std::env::var("HOME").unwrap_or_default();
        json!({"showTray":true,"networkSpeed":false,"screenshotShortcut":false,"hideOnCut":false,"confirmDelete":true,"openAfterCreate":false,"sound":false,"externalDisks":true,"cloudShortcut":false,"terminalTab":true,"showIcons":true,"groupMenus":true,"inputSourceRules":[],"disabled":[],"templates":[],"favorites":[{"name":"桌面","path":format!("{h}/Desktop")},{"name":"下载","path":format!("{h}/Downloads")},{"name":"文稿","path":format!("{h}/Documents")}],"apps":[{"name":"终端","id":"com.apple.Terminal"},{"name":"iTerm2","id":"com.googlecode.iterm2"},{"name":"VS Code","id":"com.microsoft.VSCode"},{"name":"Typora","id":"abnerworks.Typora"},{"name":"PyCharm","id":"com.jetbrains.pycharm.ce"},{"name":"IntelliJ IDEA","id":"com.jetbrains.intellij.ce"},{"name":"CLion","id":"com.jetbrains.CLion"},{"name":"Android Studio","id":"com.google.android.studio"},{"name":"Obsidian","id":"md.obsidian"}],"menuLevels":{},"menuGroupLevels":{},"menuOrder":["create","cut","paste","copy","move","favorites","open_app","info","convert","compress","extract","icons","tools"]})
    }

    fn normalize_config(mut v: Value) -> Value {
        if let Some(obj) = v.as_object_mut() {
            obj.entry("screenshotShortcut").or_insert(json!(false));
        }
        v
    }

    fn config(&self) -> Result<Value> {
        let p = self.config_path();
        let meta = match fs::metadata(&p) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let mut cache = self.config_cache.lock().unwrap_or_else(|e| e.into_inner());
                *cache = None;
                return Ok(Self::normalize_config(self.defaults()));
            }
            Err(e) => return Err(e.into()),
        };
        let fp = FileFingerprint::of(&meta);
        {
            let cache = self.config_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((cached_fp, ref cached_val)) = *cache
                && cached_fp == fp
            {
                return Ok(cached_val.clone());
            }
        }
        let loaded = Self::normalize_config(serde_json::from_slice(&fs::read(&p)?)?);
        let mut cache = self.config_cache.lock().unwrap_or_else(|e| e.into_inner());
        *cache = Some((fp, loaded.clone()));
        Ok(loaded)
    }

    fn validate_config(v: &Value) -> Result<()> {
        ensure!(v.is_object(), "配置格式错误");
        for k in ["templates", "favorites", "apps", "disabled", "menuOrder"] {
            ensure!(v[k].is_array(), "无效配置项：{k}");
        }
        if let Some(flag) = v.get("screenshotShortcut") {
            ensure!(flag.is_boolean(), "无效配置项：screenshotShortcut");
        }
        if let Some(rules) = v.get("inputSourceRules") {
            let mut applications = std::collections::HashSet::new();
            for rule in rules.as_array().context("输入法规则必须是列表")? {
                let bundle_id = strv(rule, "bundleID")?;
                ensure!(
                    !bundle_id.trim().is_empty() && applications.insert(bundle_id),
                    "输入法规则需要唯一的应用标识"
                );
                ensure!(!strv(rule, "name")?.trim().is_empty(), "缺少应用名称");
                let default = &rule["defaultSourceID"];
                ensure!(
                    default.is_null()
                        || default.as_str().is_some_and(|id| !id.trim().is_empty()),
                    "无效的默认输入法"
                );
                ensure!(
                    rule["rememberLast"].is_boolean()
                        && rule["forceEnglishPunctuation"].is_boolean(),
                    "无效的输入法规则选项"
                );
            }
        }
        if let Some(levels) = v.get("menuLevels") {
            let levels = levels.as_object().context("菜单层级配置必须是对象")?;
            for level in levels.values() {
                ensure!(
                    level.as_u64().is_some_and(|n| (1..=3).contains(&n)),
                    "菜单层级只能是一级、二级或三级"
                );
            }
        }
        if let Some(levels) = v.get("menuGroupLevels") {
            let levels = levels.as_object().context("菜单分组位置必须是对象")?;
            for level in levels.values() {
                ensure!(
                    level.as_u64().is_some_and(|n| (1..=2).contains(&n)),
                    "菜单分组只能放在一级或二级，子项默认跟随分组"
                );
            }
        }
        Ok(())
    }

    fn save_config_locked(&self, v: &Value) -> Result<()> {
        Self::validate_config(v)?;
        let p = self.config_path();
        files::atomic_json(&p, v)?;
        if let Ok(meta) = fs::metadata(&p) {
            let mut cache = self.config_cache.lock().unwrap_or_else(|e| e.into_inner());
            *cache = Some((FileFingerprint::of(&meta), Self::normalize_config(v.clone())));
        }
        Ok(())
    }

    fn cut_items_locked(&self) -> Result<Value> {
        self.read("cut.json", json!([]))
    }

    fn restore_cut_item_hidden(item: &Value) -> Result<()> {
        let did_set = item
            .get("didSetHidden")
            .and_then(Value::as_bool)
            .unwrap_or_else(|| (item["flags"].as_u64().unwrap_or(0) as u32 & libc::UF_HIDDEN) == 0);
        if !did_set {
            return Ok(());
        }
        let p = Path::new(strv(item, "path")?);
        if files::exists(p) {
            let m = fs::symlink_metadata(p)?;
            if m.st_ino() == item["inode"].as_u64().unwrap_or(0)
                && m.st_dev() == item["device"].as_u64().unwrap_or(0)
            {
                files::hidden(p, false)?;
            }
        }
        Ok(())
    }

    fn cancel_cut_locked(&self) -> Result<()> {
        let items = self.cut_items_locked()?;
        for i in items.as_array().context("剪切状态损坏")? {
            Self::restore_cut_item_hidden(i)?;
        }
        files::atomic_json(&self.cut_path(), &json!([]))
    }

    /// Recover an orphaned `inflight_paste.json` once the caller has verified that no live
    /// move executor holds `move.lock`. Caller must also hold `state.lock`.
    fn recover_orphaned_inflight_locked(&self) -> Result<()> {
        let inflight_path = self.inflight_paste_path();
        if !inflight_path.exists() {
            return Ok(());
        }
        let inflight: Value = match fs::read(&inflight_path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
        {
            Some(v) => v,
            None => {
                let _ = fs::remove_file(&inflight_path);
                return Ok(());
            }
        };
        let Some(items) = inflight["items"].as_array() else {
            let _ = fs::remove_file(&inflight_path);
            return Ok(());
        };

        let mut retryable = Vec::new();
        let mut ambiguous = Vec::new();

        for item in items {
            let _ = Self::restore_cut_item_hidden(item);
            let state = item["state"].as_str().unwrap_or("pending");
            if state == "completed" {
                continue;
            }
            let Some(src_str) = item["path"].as_str() else {
                continue;
            };
            let src = Path::new(src_str);
            let chosen_target = item["chosen_target"].as_str().map(PathBuf::from);
            let target_exists = chosen_target.as_deref().is_some_and(files::exists);
            let source_matches = files::exists(src)
                && fs::symlink_metadata(src).is_ok_and(|m| {
                    m.st_ino() == item["inode"].as_u64().unwrap_or(0)
                        && m.st_dev() == item["device"].as_u64().unwrap_or(0)
                });
            let proven_unpublished = matches!(state, "pending" | "failed_unpublished")
                || (state == "publishing" && !target_exists);

            if proven_unpublished && source_matches {
                retryable.push(json!({
                    "path": src_str,
                    "flags": item["flags"],
                    "didSetHidden": false,
                    "inode": item["inode"],
                    "device": item["device"],
                }));
            } else {
                let reason = if target_exists && files::exists(src) {
                    "both_exist_source_cleanup_incomplete"
                } else if target_exists {
                    "target_published_source_missing_or_changed"
                } else {
                    "source_missing_or_identity_changed"
                };
                ambiguous.push(json!({
                    "source": src_str,
                    "target": chosen_target,
                    "state": state,
                    "reason": reason,
                }));
            }
        }

        let current_cut = self.cut_items_locked()?;
        let has_newer_cut = current_cut
            .as_array()
            .is_some_and(|arr| !arr.is_empty());

        if !retryable.is_empty() {
            if !has_newer_cut {
                files::atomic_json(&self.cut_path(), &json!(retryable))?;
            } else {
                for item in retryable {
                    ambiguous.push(json!({
                        "source": item["path"],
                        "target": Value::Null,
                        "state": "unpublished",
                        "reason": "unpublished_preserved_due_to_newer_cut",
                    }));
                }
            }
        }

        if !ambiguous.is_empty() {
            let mut existing = self
                .read("recovered_paste.json", json!([]))
                .unwrap_or_else(|_| json!([]));
            if let Some(arr) = existing.as_array_mut() {
                arr.extend(ambiguous);
                let _ = files::atomic_json(&self.recovered_paste_path(), &existing);
            }
        }

        let _ = fs::remove_file(&inflight_path);
        Ok(())
    }

    /// Best-effort recovery from non-move commands: only runs if no move executor is active
    /// in either the current process or another `--request` CLI process.
    fn try_recover_if_move_idle(&self) -> Result<()> {
        if !self.inflight_paste_path().exists() {
            return Ok(());
        }
        let Ok(_inproc_move) = self.move_mutex.try_lock() else {
            return Ok(());
        };
        let Some(_cross_move) =
            files::CrossProcessFileLock::try_acquire(&self.root.join("move.lock"))?
        else {
            return Ok(());
        };
        let (_state_mem, _state_file) = self.acquire_state()?;
        self.recover_orphaned_inflight_locked()
    }

    fn ensure_no_inflight_overlap_locked(&self, candidate_paths: &[PathBuf]) -> Result<()> {
        let inflight_path = self.inflight_paste_path();
        if !inflight_path.exists() {
            return Ok(());
        }
        let Ok(bytes) = fs::read(&inflight_path) else {
            return Ok(());
        };
        let Ok(inflight) = serde_json::from_slice::<Value>(&bytes) else {
            return Ok(());
        };
        let Some(items) = inflight["items"].as_array() else {
            return Ok(());
        };
        for item in items {
            if item["state"].as_str() == Some("completed") {
                continue;
            }
            if let Some(src) = item["path"].as_str() {
                let src_path = Path::new(src);
                for cand in candidate_paths {
                    ensure!(
                        !paths_overlap(cand, src_path),
                        "所选项目正在后台粘贴移动中，请等待当前粘贴完成后再操作"
                    );
                }
            }
            if let Some(dst) = item["chosen_target"].as_str() {
                let dst_path = Path::new(dst);
                for cand in candidate_paths {
                    ensure!(
                        !paths_overlap(cand, dst_path),
                        "所选项目与正在后台粘贴的目标路径冲突，请等待完成后再操作"
                    );
                }
            }
        }
        Ok(())
    }

    fn execute_paste(&self, v: &Value) -> Result<Value> {
        let (_move_mem, _move_file) = self.acquire_move()?;
        let dir = files::directory(Path::new(strv(v, "dir")?))?;
        let inflight_path = self.inflight_paste_path();

        let mut inflight = {
            let (_state_mem, _state_file) = self.acquire_state()?;
            // Since we hold MoveLock, any leftover inflight journal belongs to a dead executor.
            self.recover_orphaned_inflight_locked()?;

            let cut = self.cut_items_locked()?;
            let list = cut.as_array().context("剪切状态错误")?;
            ensure!(!list.is_empty(), "没有待粘贴的文件");

            let mut sources = Vec::with_capacity(list.len());
            for i in list {
                let path = PathBuf::from(strv(i, "path")?);
                let m = fs::symlink_metadata(&path)
                    .with_context(|| format!("文件不存在：{}", path.display()))?;
                ensure!(
                    m.st_ino() == i["inode"].as_u64().unwrap_or(0)
                        && m.st_dev() == i["device"].as_u64().unwrap_or(0),
                    "剪切后的文件已被替换，请重新选择"
                );
                sources.push(path);
            }
            files::validate_sources(&sources)?;
            for p in &sources {
                files::protected(p)?;
                if p.is_dir() && !p.is_symlink() {
                    let src = fs::canonicalize(p)?;
                    ensure!(!dir.starts_with(src), "目标不能位于源文件夹内部");
                }
            }
            for i in list {
                Self::restore_cut_item_hidden(i)?;
            }

            let journal_items: Vec<Value> = list
                .iter()
                .map(|i| {
                    json!({
                        "path": i["path"],
                        "flags": i["flags"],
                        "didSetHidden": false,
                        "inode": i["inode"],
                        "device": i["device"],
                        "state": "pending",
                        "chosen_target": Value::Null,
                    })
                })
                .collect();
            let journal = json!({
                "dest_dir": dir,
                "items": journal_items,
            });
            files::atomic_json(&inflight_path, &journal)?;
            files::atomic_json(&self.cut_path(), &json!([]))?;
            journal
        };

        let item_count = inflight["items"].as_array().map_or(0, Vec::len);
        let mut done = Vec::new();
        let mut errors = Vec::new();

        for idx in 0..item_count {
            let src = PathBuf::from(
                inflight["items"][idx]["path"]
                    .as_str()
                    .unwrap_or_default(),
            );
            let filename = match src.file_name() {
                Some(n) => n.to_string_lossy().into_owned(),
                None => {
                    inflight["items"][idx]["state"] = json!("failed_unpublished");
                    let _ = files::atomic_json(&inflight_path, &inflight);
                    errors.push(json!({"source": src, "phase": "unpublished", "error": "无效文件名"}));
                    continue;
                }
            };
            let target = match files::unique(&dir, &filename) {
                Ok(t) => t,
                Err(e) => {
                    inflight["items"][idx]["state"] = json!("failed_unpublished");
                    let _ = files::atomic_json(&inflight_path, &inflight);
                    errors.push(json!({"source": src, "phase": "unpublished", "error": e.to_string()}));
                    continue;
                }
            };

            // Persist target intent BEFORE publishing so a crash right after RENAME_EXCL is detectable.
            inflight["items"][idx]["chosen_target"] = json!(target);
            inflight["items"][idx]["state"] = json!("publishing");
            let _ = files::atomic_json(&inflight_path, &inflight);

            match files::rename_exclusive(&src, &target) {
                Ok(()) => {
                    inflight["items"][idx]["state"] = json!("completed");
                    let _ = files::atomic_json(&inflight_path, &inflight);
                    done.push(json!({"source": src, "path": target}));
                }
                Err(e)
                    if e.downcast_ref::<std::io::Error>()
                        .and_then(|io_err| io_err.raw_os_error())
                        == Some(libc::EXDEV) =>
                {
                    match files::copy_one(&src, &target) {
                        Ok(()) => {
                            inflight["items"][idx]["state"] = json!("published_cleaning_source");
                            let _ = files::atomic_json(&inflight_path, &inflight);
                            match files::remove(&src) {
                                Ok(()) => {
                                    inflight["items"][idx]["state"] = json!("completed");
                                    let _ = files::atomic_json(&inflight_path, &inflight);
                                    done.push(json!({"source": src, "path": target}));
                                }
                                Err(rm_err) => {
                                    inflight["items"][idx]["state"] = json!("failed_source_cleanup");
                                    let _ = files::atomic_json(&inflight_path, &inflight);
                                    errors.push(json!({
                                        "source": src,
                                        "target": target,
                                        "phase": "source_cleanup_failed",
                                        "error": format!("目标已生成（{}），但清理原文件失败：{rm_err}。为避免重复生成副本，未将其重新放回待粘贴列表。", target.display()),
                                    }));
                                }
                            }
                        }
                        Err(cp_err) => {
                            inflight["items"][idx]["state"] = json!("failed_unpublished");
                            let _ = files::atomic_json(&inflight_path, &inflight);
                            errors.push(json!({
                                "source": src,
                                "phase": "unpublished",
                                "error": cp_err.to_string(),
                            }));
                        }
                    }
                }
                Err(e) => {
                    inflight["items"][idx]["state"] = json!("failed_unpublished");
                    let _ = files::atomic_json(&inflight_path, &inflight);
                    errors.push(json!({
                        "source": src,
                        "phase": "unpublished",
                        "error": e.to_string(),
                    }));
                }
            }
        }

        let mut preserved_new_cut = false;
        {
            let (_state_mem, _state_file) = self.acquire_state()?;
            let mut retryable_left = Vec::new();
            if let Some(items) = inflight["items"].as_array() {
                for item in items {
                    if item["state"].as_str() == Some("failed_unpublished")
                        && let Some(p_str) = item["path"].as_str()
                    {
                        let p = Path::new(p_str);
                        if files::exists(p)
                            && fs::symlink_metadata(p).is_ok_and(|m| {
                                m.st_ino() == item["inode"].as_u64().unwrap_or(0)
                                    && m.st_dev() == item["device"].as_u64().unwrap_or(0)
                            })
                        {
                            retryable_left.push(json!({
                                "path": item["path"],
                                "flags": item["flags"],
                                "didSetHidden": false,
                                "inode": item["inode"],
                                "device": item["device"],
                            }));
                        }
                    }
                }
            }

            if !retryable_left.is_empty() {
                let current_cut = self.cut_items_locked()?;
                if current_cut.as_array().is_some_and(Vec::is_empty) {
                    files::atomic_json(&self.cut_path(), &json!(retryable_left))?;
                } else {
                    // Never clobber or contaminate a newer cut batch created while paste was running.
                    preserved_new_cut = true;
                }
            }
            let _ = fs::remove_file(&inflight_path);
        }

        let mut out_val = json!({
            "paths": done.iter().map(|x| x["path"].clone()).collect::<Vec<_>>(),
            "completed": done,
            "errors": errors,
        });
        if preserved_new_cut {
            out_val["preservedNewCut"] = json!(true);
        }
        Ok(out_val)
    }

    pub fn execute(&mut self, v: Value) -> Result<Value> {
        self.execute_shared(v)
    }

    pub fn execute_shared(&self, v: Value) -> Result<Value> {
        let cmd = strv(&v, "cmd")?;
        match cmd {
            "state" => {
                self.try_recover_if_move_idle()?;
                let (config, cut, recovered) = {
                    let (_state_mem, _state_file) = self.acquire_state()?;
                    (
                        self.config()?,
                        self.cut_items_locked()?,
                        self.read("recovered_paste.json", json!([]))
                            .unwrap_or_else(|_| json!([])),
                    )
                };
                Ok(json!({
                    "license": "free",
                    "version": env!("CARGO_PKG_VERSION"),
                    "home": std::env::var("HOME").unwrap_or_default(),
                    "config": config,
                    "formats": templates::formats(),
                    "cut": cut,
                    "recoveredPaste": recovered,
                    "configPath": self.config_path(),
                }))
            }
            "clear_recovered_paste" => {
                let (_state_mem, _state_file) = self.acquire_state()?;
                let p = self.recovered_paste_path();
                if p.exists() {
                    let _ = fs::remove_file(p);
                }
                Ok(json!({"cleared": true}))
            }
            "save_config" => {
                let (_state_mem, _state_file) = self.acquire_state()?;
                self.save_config_locked(&v["config"])?;
                Ok(json!({"saved":true}))
            }
            "create" => {
                let dir = files::directory(Path::new(strv(&v, "dir")?))?;
                let name = files::name(v["name"].as_str().unwrap_or("未命名"))?;
                let config = {
                    let (_state_mem, _state_file) = self.acquire_state()?;
                    self.config()?
                };
                if let Some(id) = v["template"].as_str() {
                    let t = config["templates"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .find(|t| t["id"] == id)
                        .context("模板不存在")?;
                    let src = Path::new(strv(t, "path")?);
                    let ext = src.extension().unwrap_or_default().to_string_lossy();
                    let filename = if Path::new(name).extension().is_some() {
                        name.into()
                    } else {
                        format!("{name}.{ext}")
                    };
                    let p = files::unique(&dir, &filename)?;
                    files::copy_one(src, &p)?;
                    return Ok(out(p));
                }
                let format = v["format"].as_str().unwrap_or("txt");
                let filename = if Path::new(name).extension().is_some() {
                    name.into()
                } else {
                    format!("{name}.{format}")
                };
                let p = files::unique(&dir, &filename)?;
                templates::create(&p, format)?;
                Ok(out(p))
            }
            "template_add" => {
                let src = Path::new(strv(&v, "path")?);
                ensure!(files::exists(src), "模板文件不存在");
                let id = files::id();
                let folder = self.root.join("templates").join(&id);
                fs::create_dir_all(&folder)?;
                let p = folder.join(src.file_name().context("无效模板")?);
                files::copy_one(src, &p)?;
                let (_state_mem, _state_file) = self.acquire_state()?;
                let mut config = self.config()?;
                let t = json!({"id":id,"name":v["name"].as_str().unwrap_or("自定义模板"),"path":p,"ext":src.extension().unwrap_or_default().to_string_lossy(),"enabled":true});
                config["templates"].as_array_mut().unwrap().push(t.clone());
                self.save_config_locked(&config)?;
                Ok(t)
            }
            "copy" => {
                let _permit = self.acquire_heavy();
                files::transfer(&paths(&v)?, Path::new(strv(&v, "dir")?), false)
            }
            "move" => {
                let (_move_mem, _move_file) = self.acquire_move()?;
                files::transfer(&paths(&v)?, Path::new(strv(&v, "dir")?), true)
            }
            "cut" => {
                let p = paths(&v)?;
                self.try_recover_if_move_idle()?;
                let (_state_mem, _state_file) = self.acquire_state()?;
                self.ensure_no_inflight_overlap_locked(&p)?;
                self.cancel_cut_locked()?;
                let hide = self.config()?["hideOnCut"] == true;
                let mut items = vec![];
                for p in p {
                    files::protected(&p)?;
                    let m = fs::symlink_metadata(&p)?;
                    let did_set_hidden = hide && (m.st_flags() & libc::UF_HIDDEN == 0);
                    items.push(json!({
                        "path": p,
                        "flags": m.st_flags(),
                        "didSetHidden": did_set_hidden,
                        "inode": m.st_ino(),
                        "device": m.st_dev(),
                    }));
                }
                files::atomic_json(&self.cut_path(), &json!(items))?;
                if hide {
                    for i in &items {
                        if i["didSetHidden"] == true
                            && let Err(e) =
                                files::hidden(Path::new(i["path"].as_str().unwrap()), true)
                        {
                            self.cancel_cut_locked()?;
                            return Err(e);
                        }
                    }
                }
                Ok(json!({"count":items.len()}))
            }
            "cancel_cut" => {
                self.try_recover_if_move_idle()?;
                let (_state_mem, _state_file) = self.acquire_state()?;
                self.cancel_cut_locked()?;
                Ok(json!({"cancelled":true}))
            }
            "paste" => self.execute_paste(&v),
            "info" => {
                let _permit = self.acquire_heavy();
                Ok(json!({"files":paths(&v)?.iter().map(|p|files::info(p)).collect::<Result<Vec<_>>>()?}))
            }
            "delete" => {
                ensure!(v["confirmed"] == true, "永久删除需要明确确认");
                let p = paths(&v)?;
                {
                    let (_state_mem, _state_file) = self.acquire_state()?;
                    self.ensure_no_inflight_overlap_locked(&p)?;
                }
                for p in &p {
                    files::protected(p)?
                }
                for p in &p {
                    files::remove(p)?
                }
                Ok(json!({"count":p.len()}))
            }
            "folder_from_name" => {
                let mut result = vec![];
                for p in paths(&v)? {
                    let dest = files::unique(
                        p.parent().unwrap(),
                        &p.file_stem().unwrap_or_default().to_string_lossy(),
                    )?;
                    fs::create_dir(&dest)?;
                    result.push(dest);
                }
                Ok(json!({"paths":result}))
            }
            "shortcut" => {
                let dir = files::directory(Path::new(strv(&v, "dir")?))?;
                let mut result = vec![];
                for p in paths(&v)? {
                    let dest = files::unique(&dir, &p.file_name().unwrap().to_string_lossy())?;
                    std::os::unix::fs::symlink(&p, &dest)?;
                    result.push(dest)
                }
                Ok(json!({"paths":result}))
            }
            "rename" => {
                let p = paths(&v)?;
                ensure!(p.len() == 1, "重命名请只选择一个文件");
                {
                    let (_state_mem, _state_file) = self.acquire_state()?;
                    self.ensure_no_inflight_overlap_locked(&p)?;
                }
                let dest = p[0].parent().unwrap().join(files::name(strv(&v, "name")?)?);
                let is_case_only_same_file = p[0] != dest
                    && fs::symlink_metadata(&p[0])
                        .ok()
                        .zip(fs::symlink_metadata(&dest).ok())
                        .is_some_and(|(ma, mb)| {
                            ma.st_dev() == mb.st_dev() && ma.st_ino() == mb.st_ino()
                        });
                if is_case_only_same_file {
                    fs::rename(&p[0], &dest)?;
                } else {
                    files::rename_exclusive(&p[0], &dest)?;
                }
                Ok(out(dest))
            }
            "hidden" => {
                let p = paths(&v)?;
                for p in &p {
                    files::hidden(p, v["hidden"] == true)?
                }
                Ok(json!({"count":p.len()}))
            }
            "writable" => {
                let p = paths(&v)?;
                for p in &p {
                    ensure!(!p.is_symlink(), "请对实际文件设置权限");
                    let mut perms = fs::metadata(p)?.permissions();
                    perms.set_mode(perms.mode() | 0o200);
                    fs::set_permissions(p, perms)?
                }
                Ok(json!({"count":p.len()}))
            }
            "dissolve" => {
                let (_move_mem, _move_file) = self.acquire_move()?;
                let mut result = vec![];
                for p in paths(&v)? {
                    files::protected(&p)?;
                    ensure!(p.is_dir() && !p.is_symlink(), "请选择实际文件夹");
                    let children = fs::read_dir(&p)?
                        .map(|e| Ok(e?.path()))
                        .collect::<Result<Vec<_>>>()?;
                    if !children.is_empty() {
                        let r = files::transfer(&children, p.parent().unwrap(), true)?;
                        ensure!(
                            r["errors"].as_array().unwrap().is_empty(),
                            "部分文件未移出：{r}"
                        );
                        result.extend(r["paths"].as_array().unwrap().clone());
                    }
                    fs::remove_dir(&p)?;
                }
                Ok(json!({"paths":result}))
            }
            "scan" => {
                let _permit = self.acquire_heavy();
                files::scan(Path::new(strv(&v, "dir")?))
            }
            "convert" => {
                let _permit = self.acquire_heavy();
                media::convert(
                    &paths(&v)?,
                    Path::new(strv(&v, "dir")?),
                    strv(&v, "format")?,
                )
            }
            "qr" => media::qr(strv(&v, "text")?, Path::new(strv(&v, "dir")?)),
            "compress" => {
                let _permit = self.acquire_heavy();
                media::compress(
                    &paths(&v)?,
                    Path::new(strv(&v, "dir")?),
                    v["format"].as_str().unwrap_or("zip"),
                )
            }
            "extract" => {
                let _permit = self.acquire_heavy();
                media::extract(&paths(&v)?, Path::new(strv(&v, "dir")?))
            }
            "archive7z" => {
                let _permit = self.acquire_heavy();
                archive::compress(
                    &paths(&v)?,
                    Path::new(strv(&v, "dir")?),
                    v["format"].as_str().unwrap_or("7z"),
                    v["password"].as_str().unwrap_or(""),
                )
            }
            "extract_auto" => {
                let _permit = self.acquire_heavy();
                let p = paths(&v)?;
                let password = v["password"].as_str().unwrap_or("");
                if password.is_empty()
                    && p.iter()
                        .all(|p| p.extension().is_some_and(|x| x.eq_ignore_ascii_case("zip")))
                {
                    media::extract(&p, Path::new(strv(&v, "dir")?))
                } else {
                    archive::extract(&p, Path::new(strv(&v, "dir")?), password)
                }
            }
            "repair_preview" | "repair_apply" => {
                let p = paths(&v)?;
                if cmd == "repair_apply" {
                    let (_state_mem, _state_file) = self.acquire_state()?;
                    self.ensure_no_inflight_overlap_locked(&p)?;
                }
                let mut names = vec![];
                let mut changes = vec![];
                for p in &p {
                    let old = p
                        .file_name()
                        .context("无效文件名")?
                        .to_str()
                        .context("文件名不是有效 UTF-8")?;
                    let bytes = match v["encoding"].as_str().unwrap_or("latin1") {
                        "gbk" => {
                            let (b, _, err) = encoding_rs::GBK.encode(old);
                            ensure!(!err, "文件名不能表示为 GBK 字节");
                            b.into_owned()
                        }
                        "big5" => {
                            let (b, _, err) = encoding_rs::BIG5.encode(old);
                            ensure!(!err, "文件名不能表示为 Big5 字节");
                            b.into_owned()
                        }
                        _ => old
                            .chars()
                            .map(|c| {
                                ensure!((c as u32) <= 255, "文件名不是 Latin-1 乱码");
                                Ok(c as u8)
                            })
                            .collect::<Result<Vec<_>>>()?,
                    };
                    let name = String::from_utf8(bytes)
                        .context("该编码不适合当前文件名，请尝试另一种编码")?;
                    files::name(&name)?;
                    let dest = p.parent().unwrap().join(&name);
                    ensure!(dest == *p || !files::exists(&dest), "目标名称已经存在");
                    names.push(json!({"old":old,"new":name}));
                    changes.push(dest);
                }
                if cmd == "repair_preview" {
                    Ok(json!({"names":names}))
                } else {
                    for (src, dest) in p.iter().zip(&changes) {
                        if src != dest {
                            files::rename_exclusive(src, dest)?;
                        }
                    }
                    Ok(json!({"paths":changes}))
                }
            }
            "copy_path" | "copy_name" => {
                let text = paths(&v)?
                    .iter()
                    .map(|p| {
                        if cmd == "copy_name" {
                            p.file_name().unwrap().to_string_lossy().into_owned()
                        } else {
                            p.to_string_lossy().into_owned()
                        }
                    })
                    .collect::<Vec<String>>()
                    .join("\n");
                // Notice: No Rust mutex or flock is held when invoking AppKit via native().
                native(json!({"cmd":"clipboard","text":text}))
            }
            "native" => native(v["request"].clone()),
            _ => bail!("未知操作：{cmd}"),
        }
    }
}
