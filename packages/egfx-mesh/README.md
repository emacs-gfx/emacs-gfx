# egfx-mesh

Unified multi-machine P2P workspace runtime for GNU Emacs 29.1+:

- **Multi-Node Encrypted P2P Mesh (`fabric`)**: Sub-5ms UDP hole-punching with SSH zero-port bootstrap and automatic per-domain/CIDR/port smart routing across nodes.
- **Persistent VT100 Terminals & AI Agent Supervisor (`egfx-mesh-shell` / `egfx-mesh-agent`)**: In-kernel VT100 screen matrix with 60 Hz dirty-row delta updates to native Emacs buffers (zero external C dependencies), instant reconnect after sleep, local predictive echo, clickable stack traces, and automatic remote CLI OAuth / dev-port handoff to `egfx-browser`.
- **Zero-Freeze Remote Shadow Files & Search (`egfx-mesh-find-file` / `egfx-mesh-rg`)**: Replaces synchronous TRAMP hooks with local NVMe shadow files, asynchronous Blake2b compare-and-swap (`CAS`) atomic writes (`ediff` merge on concurrent Agent edits), and streaming remote `ripgrep`.
- **Unified Attention Inbox (`egfx-mesh-inbox`)**: Single interrupt-driven queue aggregating blocked CLI AI Agents (`[y/n]` approvals, capacity stalls, OAuth prompts), web 2FA gates, and page change alerts across all machines.
