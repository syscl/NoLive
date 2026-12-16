fn main() {
    #[cfg(target_os = "macos")]
    {
        use std::path::PathBuf;
        use std::process::Command;

        let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
        let out_dir = PathBuf::from(std::env::var("OUT_DIR").unwrap());
        let info_plist = manifest_dir.join("Info.plist");
        let mr_helper_src = manifest_dir.join("src/mediaremote_helper.m");
        let mr_helper_out = out_dir.join("libnolive_mr.dylib");

        println!("cargo:rerun-if-changed=src/macos_bridge.mm");
        println!("cargo:rerun-if-changed=src/mediaremote_helper.m");
        println!("cargo:rerun-if-changed=Info.plist");

        cc::Build::new()
            .cpp(true)
            .file("src/macos_bridge.mm")
            .flag("-ObjC++")
            .flag("-fobjc-arc")
            .flag("-std=c++17")
            .flag("-Wall")
            .flag("-Wextra")
            .compile("nolive_macos_bridge");

        // Compile the lightweight MediaRemote helper dylib embedded into `nolive`
        // for `--now-playing` (loaded inside Apple's built-in /usr/bin/perl).
        let target_arch = match std::env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
            Ok("aarch64") => "arm64",
            Ok("x86_64") => "x86_64",
            _ => "arm64",
        };
        let mut clang = Command::new("/usr/bin/clang");
        clang
            .args([
                "-shared",
                "-O2",
                "-fobjc-arc",
                "-Wall",
                "-Wextra",
                "-arch",
                target_arch,
            ])
            .args(["-framework", "Foundation"])
            .arg(&mr_helper_src)
            .arg("-o")
            .arg(&mr_helper_out);
        let status = clang
            .status()
            .expect("failed to invoke /usr/bin/clang for libnolive_mr.dylib");
        assert!(
            status.success(),
            "compiling src/mediaremote_helper.m failed with {status}"
        );

        // Embed Info.plist directly into the Mach-O binary (`__TEXT,__info_plist`)
        // so CFBundleIdentifier and LSUIElement work even when invoked standalone.
        println!(
            "cargo:rustc-link-arg-bin=nolive=-Wl,-sectcreate,__TEXT,__info_plist,{}",
            info_plist.display()
        );

        for fw in [
            "AppKit",
            "ApplicationServices",
            "CoreFoundation",
            "CoreGraphics",
            "Foundation",
        ] {
            println!("cargo:rustc-link-lib=framework={fw}");
        }
    }
}
