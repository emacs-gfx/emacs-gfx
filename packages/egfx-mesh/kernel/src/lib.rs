//! Emacs Mesh Runtime Kernel (`egfx-mesh-kernel`).
//!
//! Pure semantic subsystem architecture:
//!   - `vault`:   SQLite WAL state substrate, origin credential vault, & event sequence ring
//!   - `fabric`:  Multi-node encrypted UDP P2P + SSH mesh, capability router, & host telemetry
//!   - `pty`:     Persistent PTY process pool, in-kernel VT100 screen grid, & semantic terminal tap
//!   - `vfs`:     Zero-freeze CAS atomic file sync, directory snapshots, & streaming ripgrep
//!   - `webhost`: Headless native WebView host supervisor & background web tab governor
//!   - `bridge`:  Web structured I/O bus, CLI rich projection (`show`), & Coding Agent Browser Eye
//!   - `compute`: Full-text page memory, noise-masked page watchers, & quick-action engine
//!   - `service`: Local NDJSON-RPC 2.0 daemon, unified Attention Inbox, & multicall Unix CLI

pub mod bridge;
pub mod compute;
pub mod fabric;
pub mod pty;
pub mod service;
pub mod vault;
pub mod vfs;
pub mod webhost;
