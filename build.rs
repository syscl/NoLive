fn main() {
    #[cfg(target_os = "macos")]
    {
        use std::path::PathBuf;

        let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
        let info_plist = manifest_dir.join("Info.plist");

        println!("cargo:rerun-if-changed=src/macos_bridge.m");
        println!("cargo:rerun-if-changed=src/fsm_ffi.h");
        println!("cargo:rerun-if-changed=Info.plist");
        println!("cargo:rerun-if-env-changed=NOLIVE_VERSION");

        // Plain Objective-C (no C++ / libc++) with ARC and exceptions disabled.
        cc::Build::new()
            .file("src/macos_bridge.m")
            .flag("-fobjc-arc")
            .flag("-fno-exceptions")
            .flag("-Wall")
            .flag("-Wextra")
            .compile("nolive_macos_bridge");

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
