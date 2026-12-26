use rustclick::Engine;
use serde_json::{Value, json};
use std::fs;
use tempfile::TempDir;

fn setup() -> (TempDir, Engine) {
    let temp = TempDir::new().unwrap();
    let engine = Engine::new(temp.path().join("settings"));
    (temp, engine)
}
fn first(v: &Value) -> std::path::PathBuf {
    v["paths"][0].as_str().unwrap().into()
}

#[test]
fn new_files_never_overwrite_and_reject_path_traversal() {
    let (t, mut e) = setup();
    let req = json!({"cmd":"create","dir":t.path(),"name":"笔记.md","format":"md"});
    let a = first(&e.execute(req.clone()).unwrap());
    fs::write(&a, "keep me").unwrap();
    let b = first(&e.execute(req).unwrap());
    assert_ne!(a, b);
    assert_eq!(fs::read_to_string(a).unwrap(), "keep me");
    assert!(
        e.execute(json!({"cmd":"create","dir":t.path(),"name":"../escape","format":"txt"}))
            .is_err()
    );
}

#[test]
fn custom_templates_are_copied_without_changing_original() {
    let (t, mut e) = setup();
    let src = t.path().join("original.pages");
    fs::write(&src, b"user supplied template bytes").unwrap();
    let v = e
        .execute(json!({"cmd":"template_add","path":src,"name":"My Pages"}))
        .unwrap();
    fs::remove_file(src).unwrap();
    let out = e
        .execute(json!({"cmd":"create","dir":t.path(),"name":"report","template":v["id"]}))
        .unwrap();
    assert_eq!(
        fs::read(first(&out)).unwrap(),
        b"user supplied template bytes"
    );
}

#[test]
fn copy_keeps_source_symlinks_and_does_not_overwrite() {
    let (t, mut e) = setup();
    let src = t.path().join("source");
    let dst = t.path().join("dest");
    fs::create_dir_all(&src).unwrap();
    fs::create_dir_all(&dst).unwrap();
    fs::write(src.join("x"), "data").unwrap();
    std::os::unix::fs::symlink("x", src.join("link")).unwrap();
    fs::write(dst.join("source"), "existing").unwrap();
    let out = e
        .execute(json!({"cmd":"copy","paths":[src],"dir":dst}))
        .unwrap();
    assert_eq!(
        fs::read_to_string(first(&out).join("link")).unwrap(),
        "data"
    );
    assert!(first(&out).join("link").is_symlink());
    assert_eq!(fs::read_to_string(dst.join("source")).unwrap(), "existing");
    assert!(src.exists());
}

#[test]
fn copy_rejects_its_own_descendant_and_nested_selection() {
    let (t, mut e) = setup();
    let src = t.path().join("source");
    fs::create_dir_all(src.join("child")).unwrap();
    assert!(
        e.execute(json!({"cmd":"copy","paths":[src],"dir":src.join("child")}))
            .is_err()
    );
    assert!(
        e.execute(json!({"cmd":"move","paths":[src,src.join("child")],"dir":t.path()}))
            .is_err()
    );
}

#[test]
fn cut_survives_restart_and_paste_moves_once() {
    let (t, mut e) = setup();
    let src = t.path().join("a.txt");
    fs::write(&src, "hello").unwrap();
    let dst = t.path().join("dest");
    fs::create_dir(&dst).unwrap();
    e.execute(json!({"cmd":"cut","paths":[src]})).unwrap();
    assert!(src.exists());
    let mut e = Engine::new(e.root.clone());
    e.execute(json!({"cmd":"paste","dir":dst})).unwrap();
    assert!(!src.exists());
    assert_eq!(fs::read_to_string(dst.join("a.txt")).unwrap(), "hello");
    assert!(e.execute(json!({"cmd":"paste","dir":dst})).is_err());
}

#[test]
fn hashes_match_known_values() {
    let (t, mut e) = setup();
    let path = t.path().join("abc");
    fs::write(&path, "abc").unwrap();
    let out = e.execute(json!({"cmd":"info","paths":[path]})).unwrap();
    assert_eq!(out["files"][0]["md5"], "900150983cd24fb0d6963f7d28e17f72");
    assert_eq!(
        out["files"][0]["sha256"],
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(
        out["files"][0]["sha1"],
        "a9993e364706816aba3e25717850c26c9cd0d89d"
    );
}

#[test]
fn permanent_delete_requires_confirmation_and_rejects_root() {
    let (t, mut e) = setup();
    let path = t.path().join("disposable");
    fs::write(&path, "delete").unwrap();
    assert!(e.execute(json!({"cmd":"delete","paths":[path]})).is_err());
    assert!(path.exists());
    e.execute(json!({"cmd":"delete","paths":[path],"confirmed":true}))
        .unwrap();
    assert!(!path.exists());
    assert!(
        e.execute(json!({"cmd":"delete","paths":["/"],"confirmed":true}))
            .is_err()
    );
}

#[test]
fn archive_round_trip_and_zip_slip_protection() {
    let (t, mut e) = setup();
    let path = t.path().join("文稿.txt");
    fs::write(&path, "hi").unwrap();
    let zip = first(
        &e.execute(json!({"cmd":"compress","paths":[path],"dir":t.path(),"format":"zip"}))
            .unwrap(),
    );
    let out = first(
        &e.execute(json!({"cmd":"extract","paths":[zip],"dir":t.path()}))
            .unwrap(),
    );
    assert_eq!(fs::read_to_string(out.join("文稿.txt")).unwrap(), "hi");
    let bad = t.path().join("bad.zip");
    let mut z = zip::ZipWriter::new(fs::File::create(&bad).unwrap());
    z.start_file("../escaped", zip::write::SimpleFileOptions::default())
        .unwrap();
    std::io::Write::write_all(&mut z, b"bad").unwrap();
    z.finish().unwrap();
    assert!(
        e.execute(json!({"cmd":"extract","paths":[bad],"dir":t.path()}))
            .is_err()
    );
    assert!(!t.path().join("escaped").exists());
}

#[test]
fn images_convert_to_real_webp_and_qr_is_png() {
    let (t, mut e) = setup();
    let p = t.path().join("in.png");
    image::RgbImage::from_pixel(8, 8, image::Rgb([120, 30, 200]))
        .save(&p)
        .unwrap();
    let out = first(
        &e.execute(json!({"cmd":"convert","paths":[p],"dir":t.path(),"format":"webp"}))
            .unwrap(),
    );
    assert_eq!(image::open(out).unwrap().width(), 8);
    let qr = first(
        &e.execute(json!({"cmd":"qr","text":"RustClick 中文","dir":t.path()}))
            .unwrap(),
    );
    assert!(image::open(qr).unwrap().width() >= 256);
}

#[test]
fn office_templates_are_real_packages() {
    let (t, mut e) = setup();
    for (format, member) in [
        ("docx", "word/document.xml"),
        ("xlsx", "xl/workbook.xml"),
        ("pptx", "ppt/presentation.xml"),
    ] {
        let p = first(
            &e.execute(json!({"cmd":"create","dir":t.path(),"name":format,"format":format}))
                .unwrap(),
        );
        let mut z = zip::ZipArchive::new(fs::File::open(p).unwrap()).unwrap();
        assert!(z.by_name("[Content_Types].xml").is_ok());
        assert!(z.by_name(member).is_ok());
    }
}

#[test]
fn preferences_roundtrip_and_no_paid_gate() {
    let (_t, mut e) = setup();
    let mut state = e.execute(json!({"cmd":"state"})).unwrap();
    assert_eq!(state["license"], "free");
    assert_eq!(state["config"]["networkSpeed"], false);
    assert_eq!(state["config"]["screenshotShortcut"], false);
    state["config"]["networkSpeed"] = json!(true);
    state["config"]["screenshotShortcut"] = json!(true);
    state["config"]["showTray"] = json!(false);
    e.execute(json!({"cmd":"save_config","config":state["config"]}))
        .unwrap();
    let mut restarted = Engine::new(e.root.clone());
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"]["showTray"],
        false
    );
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"]["networkSpeed"],
        true
    );
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"]["screenshotShortcut"],
        true
    );
    let mut bad = state["config"].clone();
    bad["screenshotShortcut"] = json!("yes");
    assert!(e.execute(json!({"cmd":"save_config","config":bad})).is_err());
}

#[test]
fn folders_shortcuts_rename_and_scan_are_real_operations() {
    let (t, mut e) = setup();
    let p = t.path().join("résumé.txt");
    fs::write(&p, "content").unwrap();
    let folder = first(
        &e.execute(json!({"cmd":"folder_from_name","paths":[p]}))
            .unwrap(),
    );
    assert!(folder.is_dir());
    let link = first(
        &e.execute(json!({"cmd":"shortcut","paths":[p],"dir":folder}))
            .unwrap(),
    );
    assert_eq!(fs::read_to_string(link).unwrap(), "content");
    let renamed = first(
        &e.execute(json!({"cmd":"rename","paths":[p],"name":"new.txt"}))
            .unwrap(),
    );
    assert!(!p.exists());
    assert!(renamed.exists());
    let scan = e.execute(json!({"cmd":"scan","dir":t.path()})).unwrap();
    assert!(scan["bytes"].as_u64().unwrap() >= 7);
}

#[test]
fn hidden_cut_can_be_cancelled_and_restores_original_flags() {
    use std::os::macos::fs::MetadataExt;
    let (t, mut e) = setup();
    let p = t.path().join("visible");
    fs::write(&p, "data").unwrap();
    let mut s = e.execute(json!({"cmd":"state"})).unwrap();
    s["config"]["hideOnCut"] = json!(true);
    e.execute(json!({"cmd":"save_config","config":s["config"]}))
        .unwrap();
    e.execute(json!({"cmd":"cut","paths":[p]})).unwrap();
    assert_ne!(fs::metadata(&p).unwrap().st_flags() & libc::UF_HIDDEN, 0);
    e.execute(json!({"cmd":"cancel_cut"})).unwrap();
    assert_eq!(fs::metadata(&p).unwrap().st_flags() & libc::UF_HIDDEN, 0);
}

#[test]
fn encrypted_archive_round_trip_and_wrong_password_preserve_archive() {
    let (t, mut e) = setup();
    let p = t.path().join("confidential.txt");
    fs::write(&p, "private text").unwrap();
    let archive=first(&e.execute(json!({"cmd":"archive7z","paths":[p],"dir":t.path(),"format":"7z","password":"testing123"})).unwrap());
    assert!(
        e.execute(
            json!({"cmd":"extract_auto","paths":[archive],"dir":t.path(),"password":"wrong"})
        )
        .is_err()
    );
    let result = first(
        &e.execute(
            json!({"cmd":"extract_auto","paths":[archive],"dir":t.path(),"password":"testing123"}),
        )
        .unwrap(),
    );
    assert_eq!(
        fs::read_to_string(result.join("confidential.txt")).unwrap(),
        "private text"
    );
    assert!(archive.exists());
}
#[test]
fn filename_repair_has_preview_before_change() {
    let (t, mut e) = setup();
    let p = t.path().join("cafÃ©.txt");
    fs::write(&p, "café").unwrap();
    let preview = e
        .execute(json!({"cmd":"repair_preview","paths":[p],"encoding":"latin1"}))
        .unwrap();
    assert_eq!(preview["names"][0]["new"], "café.txt");
    assert!(p.exists());
    let result = e
        .execute(json!({"cmd":"repair_apply","paths":[p],"encoding":"latin1"}))
        .unwrap();
    assert_eq!(fs::read_to_string(first(&result)).unwrap(), "café");
    assert!(!p.exists());
}

#[test]
fn ipad_pro_icon_uses_only_the_valid_two_x_scale() {
    let (t, mut e) = setup();
    let p = t.path().join("icon.png");
    image::RgbImage::new(32, 32).save(&p).unwrap();
    let result = e
        .execute(json!({"cmd":"convert","paths":[p],"dir":t.path(),"format":"ios_icons"}))
        .unwrap();
    let manifest: Value =
        serde_json::from_slice(&fs::read(first(&result).join("Contents.json")).unwrap()).unwrap();
    let entries: Vec<_> = manifest["images"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|x| x["size"] == "83.5x83.5")
        .collect();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["scale"], "2x");
}

#[test]
fn menu_levels_persist_and_reject_invalid_depths() {
    let (t, mut e) = setup();
    let mut config = e.execute(json!({"cmd":"state"})).unwrap()["config"].clone();
    config["menuLevels"] = json!({"copy_path":1,"create:md":2,"open_app:com.apple.Terminal":3});
    e.execute(json!({"cmd":"save_config","config":config}))
        .unwrap();
    let mut restarted = Engine::new(t.path().join("settings"));
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"]["menuLevels"],
        config["menuLevels"]
    );
    for invalid in [
        json!({"copy_path":0}),
        json!({"copy_path":4}),
        json!({"copy_path":true}),
        json!({"copy_path":1.5}),
        json!([]),
    ] {
        let mut bad = config.clone();
        bad["menuLevels"] = invalid;
        assert!(
            e.execute(json!({"cmd":"save_config","config":bad}))
                .is_err(),
            "invalid menu depth must be rejected"
        );
    }
    assert_eq!(
        e.execute(json!({"cmd":"state"})).unwrap()["config"]["menuLevels"],
        config["menuLevels"]
    );
}

#[test]
fn legacy_configs_can_be_saved_without_menu_levels() {
    let (_t, mut e) = setup();
    let mut config = e.execute(json!({"cmd":"state"})).unwrap()["config"].clone();
    config.as_object_mut().unwrap().remove("menuLevels");
    config.as_object_mut().unwrap().remove("menuGroupLevels");
    e.execute(json!({"cmd":"save_config","config":config}))
        .unwrap();
}

#[test]
fn input_source_rules_survive_restart_and_invalid_updates_preserve_saved_rules() {
    let (t, mut engine) = setup();
    let mut config = engine.execute(json!({"cmd":"state"})).unwrap()["config"].clone();
    // Existing installations can save their old config before visiting the input source page.
    config.as_object_mut().unwrap().remove("inputSourceRules");
    engine
        .execute(json!({"cmd":"save_config","config":config}))
        .unwrap();
    let rule = json!({
        "bundleID": "com.apple.Terminal", "name": "终端", "defaultSourceID": null,
        "rememberLast": false, "forceEnglishPunctuation": true
    });
    let pinyin_rule = json!({
        "bundleID": "com.openai.codex", "name": "ChatGPT", "defaultSourceID": "mode:pinyin",
        "rememberLast": false, "forceEnglishPunctuation": false
    });
    let english_rule = json!({
        "bundleID": "com.googlecode.iterm2", "name": "iTerm", "defaultSourceID": "mode:english",
        "rememberLast": false, "forceEnglishPunctuation": true
    });
    config["inputSourceRules"] = json!([rule, pinyin_rule, english_rule]);
    engine
        .execute(json!({"cmd":"save_config","config":config}))
        .unwrap();
    let mut restarted = Engine::new(t.path().join("settings"));
    let mut duplicate = config.clone();
    duplicate["inputSourceRules"] = json!([rule, rule]);
    assert!(
        restarted
            .execute(json!({"cmd":"save_config","config":duplicate}))
            .is_err()
    );
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"],
        config
    );
}

#[test]
fn menu_group_positions_are_independent_and_validated() {
    let (t, mut e) = setup();
    let mut config = e.execute(json!({"cmd":"state"})).unwrap()["config"].clone();
    config["menuLevels"] = json!({"create:md":1});
    config["menuGroupLevels"] = json!({"create":1,"copy":2});
    e.execute(json!({"cmd":"save_config","config":config}))
        .unwrap();
    let mut restarted = Engine::new(t.path().join("settings"));
    assert_eq!(
        restarted.execute(json!({"cmd":"state"})).unwrap()["config"],
        config
    );
    for invalid in [
        json!({"create":0}),
        json!({"create":3}),
        json!({"create":true}),
        json!({"create":1.5}),
        json!([]),
    ] {
        let mut bad = config.clone();
        bad["menuGroupLevels"] = invalid;
        assert!(
            e.execute(json!({"cmd":"save_config","config":bad}))
                .is_err(),
            "invalid group position must be rejected"
        );
    }
    assert_eq!(e.execute(json!({"cmd":"state"})).unwrap()["config"], config);
}

#[test]
fn batch_source_validation_handles_hyphen_siblings_duplicates_and_hundreds_of_files() {
    let (t, mut e) = setup();
    let dir = t.path().join("project");
    let sibling = t.path().join("project-2");
    let child = dir.join("nested.txt");
    fs::create_dir_all(&dir).unwrap();
    fs::create_dir_all(&sibling).unwrap();
    fs::write(&child, "nested").unwrap();
    fs::write(sibling.join("ok.txt"), "ok").unwrap();

    // Even when 'project-2' sorts lexicographically by raw ASCII ('-' < '/') between
    // 'project' and 'project/nested.txt', component sorting must still reject ancestor+child.
    assert!(
        e.execute(json!({"cmd":"info","paths":[&dir,&sibling,&child]}))
            .is_err()
    );
    assert!(
        e.execute(json!({"cmd":"info","paths":[&child,&child]}))
            .is_err()
    );
    assert!(
        e.execute(json!({"cmd":"info","paths":[&dir,&sibling]}))
            .is_ok()
    );

    let batch_dir = t.path().join("many");
    fs::create_dir(&batch_dir).unwrap();
    let many: Vec<_> = (0..400)
        .map(|i| {
            let p = batch_dir.join(format!("item-{i:04}.txt"));
            fs::write(&p, "x").unwrap();
            p
        })
        .collect();
    let start = std::time::Instant::now();
    rustclick::files::validate_sources(&many).unwrap();
    assert!(start.elapsed().as_millis() < 500);
}

#[test]
fn direct_7z_compression_preserves_basenames_across_dirs_and_rejects_collisions() {
    let (t, mut e) = setup();
    let d1 = t.path().join("d1");
    let d2 = t.path().join("d2");
    let out_dir = t.path().join("out");
    fs::create_dir_all(d1.join("folder/sub")).unwrap();
    fs::create_dir_all(&d2).unwrap();
    fs::create_dir_all(&out_dir).unwrap();
    let dash = d1.join("-leading-dash.txt");
    let at = d1.join("@list-like.txt");
    let wild = d2.join("wild*card?.txt");
    let folder = d1.join("folder");
    fs::write(&dash, "dash").unwrap();
    fs::write(&at, "at").unwrap();
    fs::write(&wild, "wild").unwrap();
    fs::write(folder.join("sub/inside.txt"), "inside").unwrap();

    let archive = first(
        &e.execute(json!({
            "cmd": "archive7z",
            "paths": [&dash, &at, &wild, &folder],
            "dir": &out_dir,
            "format": "7z",
            "password": ""
        }))
        .unwrap(),
    );
    let extracted = first(
        &e.execute(json!({"cmd":"extract_auto","paths":[archive],"dir":&out_dir,"password":""}))
            .unwrap(),
    );
    assert_eq!(fs::read_to_string(extracted.join("-leading-dash.txt")).unwrap(), "dash");
    assert_eq!(fs::read_to_string(extracted.join("@list-like.txt")).unwrap(), "at");
    assert_eq!(fs::read_to_string(extracted.join("wild*card?.txt")).unwrap(), "wild");
    assert_eq!(
        fs::read_to_string(extracted.join("folder/sub/inside.txt")).unwrap(),
        "inside"
    );

    let collide = d2.join("-Leading-Dash.txt");
    fs::write(&collide, "collide").unwrap();
    assert!(
        e.execute(json!({
            "cmd": "archive7z",
            "paths": [&dash, &collide],
            "dir": &out_dir,
            "format": "7z",
            "password": ""
        }))
        .is_err()
    );
}

#[test]
fn regular_file_copyfile_preserves_xattrs_permissions_and_non_overwrite_alongside_ditto() {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::PermissionsExt;

    let (t, mut e) = setup();
    let src_dir = t.path().join("src");
    let dst_dir = t.path().join("dst");
    fs::create_dir_all(src_dir.join("bundle_dir")).unwrap();
    fs::create_dir_all(&dst_dir).unwrap();

    let reg = src_dir.join("regular.bin");
    fs::write(&reg, b"clone-capable regular payload").unwrap();
    fs::set_permissions(&reg, fs::Permissions::from_mode(0o751)).unwrap();

    let c_reg = CString::new(reg.as_os_str().as_bytes()).unwrap();
    let attr_name = CString::new("dev.rustclick.custom_meta").unwrap();
    let attr_val = b"xattr-preserved-123";
    let rc = unsafe {
        libc::setxattr(
            c_reg.as_ptr(),
            attr_name.as_ptr(),
            attr_val.as_ptr().cast(),
            attr_val.len(),
            0,
            0,
        )
    };
    assert_eq!(rc, 0, "setxattr on source regular file must succeed");

    let sub_dir = src_dir.join("bundle_dir");
    fs::write(sub_dir.join("nested.txt"), "dir via ditto").unwrap();
    std::os::unix::fs::symlink("nested.txt", sub_dir.join("reg_link")).unwrap();

    let copied = e
        .execute(json!({
            "cmd": "copy",
            "paths": [&reg, &sub_dir],
            "dir": &dst_dir
        }))
        .unwrap();
    assert_eq!(copied["errors"].as_array().unwrap().len(), 0);

    let copied_reg = dst_dir.join("regular.bin");
    assert_eq!(
        fs::read(&copied_reg).unwrap(),
        b"clone-capable regular payload"
    );
    let mode = fs::metadata(&copied_reg).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o751);

    let c_copied = CString::new(copied_reg.as_os_str().as_bytes()).unwrap();
    let mut buf = [0u8; 64];
    let read_len = unsafe {
        libc::getxattr(
            c_copied.as_ptr(),
            attr_name.as_ptr(),
            buf.as_mut_ptr().cast(),
            buf.len(),
            0,
            0,
        )
    };
    assert_eq!(read_len as usize, attr_val.len());
    assert_eq!(&buf[..attr_val.len()], attr_val);

    assert_eq!(
        fs::read_to_string(dst_dir.join("bundle_dir/nested.txt")).unwrap(),
        "dir via ditto"
    );
    assert!(
        fs::symlink_metadata(dst_dir.join("bundle_dir/reg_link"))
            .unwrap()
            .file_type()
            .is_symlink()
    );

    // Copying again to the same directory must allocate a unique sibling without overwriting.
    fs::write(&reg, b"updated source payload").unwrap();
    let second = first(
        &e.execute(json!({"cmd": "copy", "paths": [&reg], "dir": &dst_dir}))
            .unwrap(),
    );
    assert_ne!(second, copied_reg);
    assert_eq!(
        fs::read(&copied_reg).unwrap(),
        b"clone-capable regular payload"
    );
    assert_eq!(fs::read(&second).unwrap(), b"updated source payload");
}

#[test]
fn concurrent_shared_engine_allows_fast_ops_while_move_lock_is_held() {
    use std::sync::{Arc, Barrier};

    let (t, raw_engine) = setup();
    fs::create_dir_all(&raw_engine.root).unwrap();
    let e = Arc::new(raw_engine);

    let busy_src = t.path().join("busy.txt");
    let disjoint_src = t.path().join("disjoint.txt");
    let busy_dst_dir = t.path().join("busy_dst");
    fs::create_dir_all(&busy_dst_dir).unwrap();
    fs::write(&busy_src, "in-flight move").unwrap();
    fs::write(&disjoint_src, "disjoint cut").unwrap();

    let m = fs::symlink_metadata(&busy_src).unwrap();
    use std::os::macos::fs::MetadataExt;
    rustclick::files::atomic_json(
        &e.root.join("inflight_paste.json"),
        &json!({
            "dest_dir": &busy_dst_dir,
            "items": [{
                "path": &busy_src,
                "flags": m.st_flags(),
                "didSetHidden": false,
                "inode": m.st_ino(),
                "device": m.st_dev(),
                "state": "publishing",
                "chosen_target": busy_dst_dir.join("busy.txt"),
            }]
        }),
    )
    .unwrap();

    let locked = Arc::new(Barrier::new(2));
    let release = Arc::new(Barrier::new(2));
    let lock_path = e.root.join("move.lock");
    let locked_bg = Arc::clone(&locked);
    let release_bg = Arc::clone(&release);

    let holder = std::thread::spawn(move || {
        let _guard = rustclick::files::CrossProcessFileLock::acquire(&lock_path).unwrap();
        locked_bg.wait();
        release_bg.wait();
    });

    locked.wait();

    // Fast ops must complete promptly while `move.lock` is held, and must NOT prematurely recover
    // `inflight_paste.json` belonging to the live move lock holder.
    let state = e.execute_shared(json!({"cmd": "state"})).unwrap();
    assert!(e.root.join("inflight_paste.json").exists());
    assert_eq!(state["cut"].as_array().unwrap().len(), 0);

    let created = first(
        &e.execute_shared(json!({
            "cmd": "create",
            "dir": t.path(),
            "name": "fast_created.txt",
            "format": "txt"
        }))
        .unwrap(),
    );
    assert!(created.exists());

    // Overlapping cut with in-flight source or target must be rejected.
    assert!(
        e.execute_shared(json!({"cmd": "cut", "paths": [&busy_src]}))
            .is_err()
    );

    // Disjoint cut while paste is in flight must succeed.
    e.execute_shared(json!({"cmd": "cut", "paths": [&disjoint_src]}))
        .unwrap();
    let state_after_cut = e.execute_shared(json!({"cmd": "state"})).unwrap();
    assert_eq!(state_after_cut["cut"].as_array().unwrap().len(), 1);

    release.wait();
    holder.join().unwrap();
}

#[test]
fn partial_paste_failure_preserves_newer_cut_and_keeps_preexisting_hidden_flag() {
    use std::os::macos::fs::MetadataExt;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::Arc;

    let (t, raw_engine) = setup();
    let e = Arc::new(raw_engine);

    // Enable hideOnCut and verify pre-existing UF_HIDDEN is never stripped by cut + cancel_cut.
    let mut cfg = e.execute_shared(json!({"cmd": "state"})).unwrap()["config"].clone();
    cfg["hideOnCut"] = json!(true);
    e.execute_shared(json!({"cmd": "save_config", "config": cfg}))
        .unwrap();

    let pre_hidden = t.path().join("already_hidden.txt");
    let normal_visible = t.path().join("normal_visible.txt");
    fs::write(&pre_hidden, "secret").unwrap();
    fs::write(&normal_visible, "visible").unwrap();
    rustclick::files::hidden(&pre_hidden, true).unwrap();
    assert_ne!(
        fs::symlink_metadata(&pre_hidden).unwrap().st_flags() & libc::UF_HIDDEN,
        0
    );

    e.execute_shared(json!({"cmd": "cut", "paths": [&pre_hidden, &normal_visible]}))
        .unwrap();
    assert_ne!(
        fs::symlink_metadata(&normal_visible).unwrap().st_flags() & libc::UF_HIDDEN,
        0
    );
    e.execute_shared(json!({"cmd": "cancel_cut"})).unwrap();
    assert_ne!(
        fs::symlink_metadata(&pre_hidden).unwrap().st_flags() & libc::UF_HIDDEN,
        0,
        "pre-existing UF_HIDDEN must remain intact after cancel_cut"
    );
    assert_eq!(
        fs::symlink_metadata(&normal_visible).unwrap().st_flags() & libc::UF_HIDDEN,
        0,
        "UF_HIDDEN set by cut must be cleared on cancel_cut"
    );

    // Prepare a batch of files where one source resides in a directory made read-only before paste,
    // while a concurrent Cut #2 records a new cut batch during Paste #1.
    let batch_dir = t.path().join("batch_src");
    let locked_dir = t.path().join("locked_src");
    let paste_dst = t.path().join("paste_dst");
    fs::create_dir_all(&batch_dir).unwrap();
    fs::create_dir_all(&locked_dir).unwrap();
    fs::create_dir_all(&paste_dst).unwrap();

    let mut cut_batch = Vec::new();
    for i in 0..80 {
        let p = batch_dir.join(format!("item_{i:03}.txt"));
        fs::write(&p, "batch").unwrap();
        cut_batch.push(p);
    }
    let stuck_file = locked_dir.join("stuck.txt");
    fs::write(&stuck_file, "cannot unlink from read-only parent").unwrap();
    cut_batch.push(stuck_file.clone());

    let cut2_file = t.path().join("newer_cut.txt");
    fs::write(&cut2_file, "cut #2").unwrap();

    e.execute_shared(json!({"cmd": "cut", "paths": &cut_batch}))
        .unwrap();

    // Removing write permission on `locked_dir` allows metadata checks on `stuck.txt`
    // while causing `renamex_np` out of `locked_dir` to fail with EACCES.
    fs::set_permissions(&locked_dir, fs::Permissions::from_mode(0o555)).unwrap();

    let inflight_file = e.root.join("inflight_paste.json");
    let e_cut2 = Arc::clone(&e);
    let cut2_clone = cut2_file.clone();
    let cut2_thread = std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while !inflight_file.exists() && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert!(
            inflight_file.exists(),
            "inflight_paste.json must appear during paste"
        );
        e_cut2
            .execute_shared(json!({"cmd": "cut", "paths": [cut2_clone]}))
            .unwrap();
    });

    let paste_res = e.execute_shared(json!({"cmd": "paste", "dir": &paste_dst}));
    // Always restore directory permissions before asserting so TempDir cleanup succeeds.
    fs::set_permissions(&locked_dir, fs::Permissions::from_mode(0o755)).unwrap();
    cut2_thread.join().unwrap();

    let paste_val = paste_res.unwrap();
    assert_eq!(paste_val["paths"].as_array().unwrap().len(), 80);
    assert_eq!(paste_val["errors"].as_array().unwrap().len(), 1);
    assert_eq!(paste_val["preservedNewCut"], json!(true));
    assert!(stuck_file.exists(), "failed item must remain at source");

    let final_state = e.execute_shared(json!({"cmd": "state"})).unwrap();
    let final_cut = final_state["cut"].as_array().unwrap();
    assert_eq!(final_cut.len(), 1);
    assert_eq!(final_cut[0]["path"].as_str().unwrap(), cut2_file.to_str().unwrap());
}

#[test]
fn crash_recovery_restores_unpublished_items_and_quarantines_ambiguous_items() {
    use std::os::macos::fs::MetadataExt;

    let (t, mut e) = setup();
    fs::create_dir_all(&e.root).unwrap();
    let dst = t.path().join("dst");
    fs::create_dir_all(&dst).unwrap();

    // Case 1: Orphaned "publishing" item whose chosen_target was never created -> restored to cut.json.
    let unpublished = t.path().join("unpublished.txt");
    fs::write(&unpublished, "intact source").unwrap();
    let m1 = fs::symlink_metadata(&unpublished).unwrap();
    rustclick::files::atomic_json(
        &e.root.join("inflight_paste.json"),
        &json!({
            "dest_dir": &dst,
            "items": [{
                "path": &unpublished,
                "flags": m1.st_flags(),
                "didSetHidden": false,
                "inode": m1.st_ino(),
                "device": m1.st_dev(),
                "state": "publishing",
                "chosen_target": dst.join("unpublished.txt"),
            }]
        }),
    )
    .unwrap();

    let s1 = e.execute(json!({"cmd": "state"})).unwrap();
    assert!(!e.root.join("inflight_paste.json").exists());
    assert_eq!(s1["cut"].as_array().unwrap().len(), 1);
    assert_eq!(
        s1["cut"][0]["path"].as_str().unwrap(),
        unpublished.to_str().unwrap()
    );

    // Case 2: Orphaned unpublished item when a newer cut batch G2 already exists in cut.json ->
    // G2 is preserved and the unpublished item is logged in recoveredPaste instead of clobbering G2.
    let newer_cut = t.path().join("g2.txt");
    fs::write(&newer_cut, "g2").unwrap();
    e.execute(json!({"cmd": "cut", "paths": [&newer_cut]}))
        .unwrap();

    let unpublished2 = t.path().join("unpublished2.txt");
    fs::write(&unpublished2, "intact source 2").unwrap();
    let m2 = fs::symlink_metadata(&unpublished2).unwrap();
    rustclick::files::atomic_json(
        &e.root.join("inflight_paste.json"),
        &json!({
            "dest_dir": &dst,
            "items": [{
                "path": &unpublished2,
                "flags": m2.st_flags(),
                "didSetHidden": false,
                "inode": m2.st_ino(),
                "device": m2.st_dev(),
                "state": "publishing",
                "chosen_target": dst.join("unpublished2.txt"),
            }]
        }),
    )
    .unwrap();

    let s2 = e.execute(json!({"cmd": "state"})).unwrap();
    assert_eq!(s2["cut"].as_array().unwrap().len(), 1);
    assert_eq!(
        s2["cut"][0]["path"].as_str().unwrap(),
        newer_cut.to_str().unwrap()
    );
    assert!(
        s2["recoveredPaste"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| x["reason"] == "unpublished_preserved_due_to_newer_cut")
    );

    // Case 3: Orphaned "published_cleaning_source" where BOTH source and chosen_target exist ->
    // neither file is deleted and source is NOT re-queued into cut.json.
    e.execute(json!({"cmd": "cancel_cut"})).unwrap();
    let dup_src = t.path().join("cross_vol.txt");
    let dup_dst = dst.join("cross_vol.txt");
    fs::write(&dup_src, "cross-vol data").unwrap();
    fs::write(&dup_dst, "cross-vol data").unwrap();
    let m3 = fs::symlink_metadata(&dup_src).unwrap();
    rustclick::files::atomic_json(
        &e.root.join("inflight_paste.json"),
        &json!({
            "dest_dir": &dst,
            "items": [{
                "path": &dup_src,
                "flags": m3.st_flags(),
                "didSetHidden": false,
                "inode": m3.st_ino(),
                "device": m3.st_dev(),
                "state": "published_cleaning_source",
                "chosen_target": &dup_dst,
            }]
        }),
    )
    .unwrap();

    let s3 = e.execute(json!({"cmd": "state"})).unwrap();
    assert_eq!(s3["cut"].as_array().unwrap().len(), 0);
    assert!(dup_src.exists() && dup_dst.exists());
    assert!(
        s3["recoveredPaste"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| x["reason"] == "both_exist_source_cleanup_incomplete")
    );
}

#[test]
fn copy_preserves_directory_and_ancestor_symlinks_and_rename_supports_case_only() {
    use std::path::PathBuf;
    let (t, mut e) = setup();
    let target_dir = t.path().join("real_folder");
    fs::create_dir_all(&target_dir).unwrap();
    fs::write(target_dir.join("inside.txt"), "payload").unwrap();

    let dir_link = t.path().join("folder_shortcut");
    std::os::unix::fs::symlink(&target_dir, &dir_link).unwrap();

    // Symlink pointing to the destination directory itself: previously caused ditto infinite recursion!
    let ancestor_link = t.path().join("ancestor_shortcut");
    std::os::unix::fs::symlink(t.path(), &ancestor_link).unwrap();

    let res = e
        .execute(json!({
            "cmd": "copy",
            "paths": [&dir_link, &ancestor_link],
            "dir": t.path(),
        }))
        .unwrap();
    let copied = res["paths"].as_array().unwrap();
    assert_eq!(copied.len(), 2);
    for (idx, expected_target) in [target_dir.as_path(), t.path()].into_iter().enumerate() {
        let out_path = PathBuf::from(copied[idx].as_str().unwrap());
        let meta = fs::symlink_metadata(&out_path).unwrap();
        assert!(meta.file_type().is_symlink());
        assert_eq!(fs::read_link(&out_path).unwrap(), expected_target);
    }

    // Case-only rename on default case-insensitive APFS must succeed, while colliding with a distinct file must fail.
    let readme = t.path().join("readme.txt");
    let other = t.path().join("other.txt");
    fs::write(&readme, "case rename").unwrap();
    fs::write(&other, "keep me").unwrap();

    let renamed = e
        .execute(json!({
            "cmd": "rename",
            "paths": [&readme],
            "name": "README.txt",
        }))
        .unwrap();
    let upper_path = PathBuf::from(renamed["paths"][0].as_str().unwrap());
    assert_eq!(upper_path.file_name().unwrap(), "README.txt");
    assert_eq!(fs::read_to_string(&upper_path).unwrap(), "case rename");

    assert!(
        e.execute(json!({
            "cmd": "rename",
            "paths": [&upper_path],
            "name": "other.txt",
        }))
        .is_err()
    );
    assert_eq!(fs::read_to_string(&other).unwrap(), "keep me");
}
