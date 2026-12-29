//! Unified NDJSON-RPC 2.0 Mesh Node Daemon, Attention Inbox, & Multicall Unix CLI.

pub mod cli;
pub mod daemon;
pub mod inbox;
pub mod protocol;

pub use cli::run_ctl_cli;
pub use daemon::KernelDaemon;
pub use inbox::AttentionInbox;
pub use protocol::{
    broker_is_stale, compute_binary_fingerprint, compute_code_fingerprint, read_broker_info,
    resolve_app_root, resolve_default_store_dir, resolve_runtime_dir, EventRingBuffer, RpcFail,
    BROKER_PROTOCOL_REV, SERVER_VERSION,
};
