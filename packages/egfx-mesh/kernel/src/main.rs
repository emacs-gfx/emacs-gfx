use egfx_mesh_kernel::fabric::p2p::run_p2p_remote_agent_cli;
use egfx_mesh_kernel::service::{
    resolve_default_store_dir, resolve_runtime_dir, run_ctl_cli, KernelDaemon, SERVER_VERSION,
};

fn main() {
    let args: Vec<String> = std::env::args().collect();

    // BusyBox-style multicall dispatch (`egfx-meshd`, `egfx-mesh`, `egfx-browserd`, `egfx-browser-ctl`)
    let exe_stem = args
        .first()
        .and_then(|s| std::path::Path::new(s).file_stem())
        .and_then(|s| s.to_str())
        .unwrap_or("egfx-meshd");

    if matches!(exe_stem, "egfx-mesh" | "egfx-browser-ctl") {
        std::process::exit(run_ctl_cli(&args[1..]));
    }

    let sub = args.get(1).map(|s| s.as_str()).unwrap_or("daemon");
    match sub {
        "--version" | "-V" => {
            println!("{exe_stem} {SERVER_VERSION} (rust-mesh-kernel)");
            std::process::exit(0);
        }
        "p2p-agent" | "--remote-agent" => {
            std::process::exit(run_p2p_remote_agent_cli());
        }
        "ctl" => {
            std::process::exit(run_ctl_cli(&args[2..]));
        }
        "daemon" => {
            std::process::exit(run_daemon_cli(&args[2..]));
        }
        _ if !sub.starts_with('-') => {
            std::process::exit(run_ctl_cli(&args[1..]));
        }
        _ => {
            std::process::exit(run_daemon_cli(&args[1..]));
        }
    }
}

fn run_daemon_cli(raw_args: &[String]) -> i32 {
    let mut rdir_opt: Option<String> = None;
    let mut sdir_opt: Option<String> = None;
    let mut i = 0usize;
    while i < raw_args.len() {
        match raw_args[i].as_str() {
            "--runtime-dir" if i + 1 < raw_args.len() => {
                i += 1;
                rdir_opt = Some(raw_args[i].clone());
            }
            "--store-dir" if i + 1 < raw_args.len() => {
                i += 1;
                sdir_opt = Some(raw_args[i].clone());
            }
            "--app-root" if i + 1 < raw_args.len() => {
                i += 1;
                std::env::set_var("EGFX_BROWSER_APP_ROOT", &raw_args[i]);
            }
            _ => {}
        }
        i += 1;
    }

    let rdir = resolve_runtime_dir(rdir_opt.as_deref());
    let sdir = resolve_default_store_dir(sdir_opt.as_deref());

    let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    else {
        eprintln!("egfx-meshd: failed to initialize Tokio runtime");
        return 1;
    };

    rt.block_on(async move {
        match KernelDaemon::build(rdir, sdir) {
            Ok(daemon) => match daemon.serve().await {
                Ok(()) => 0,
                Err(e) => {
                    eprintln!("egfx-meshd: {e}");
                    1
                }
            },
            Err(e) => {
                eprintln!("egfx-meshd: {e}");
                1
            }
        }
    })
}
