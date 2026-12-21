//! Table-driven Paul Williams DEC VT500 / ECMA-48 state machine with WHATWG UTF-8 decoding.
//!
//! Decouples byte-stream state transitions from terminal grid mutations via [`VtActionSink`].
//! Uses a compile-time `14 x 256` packed `(Action, State)` transition table (`3.5 KB` L1-resident)
//! with zero heap allocations on CSI / SGR / ESC sequences and bounded buffers for OSC / DCS / APC
//! so arbitrarily large or malformed escape payloads never leak garbage text onto the screen.

pub const MAX_CSI_GROUPS: usize = 32;
pub const MAX_CSI_SUBS: usize = 6;
pub const MAX_INTERMEDIATES: usize = 4;
const MAX_OSC_BYTES: usize = 65_536;
const MAX_DCS_BYTES: usize = 16_384;
const MAX_APC_BYTES: usize = 16_384;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum State {
    Ground = 0,
    Escape = 1,
    EscapeIntermediate = 2,
    CsiEntry = 3,
    CsiParam = 4,
    CsiIntermediate = 5,
    CsiIgnore = 6,
    DcsEntry = 7,
    DcsParam = 8,
    DcsIntermediate = 9,
    DcsPassthrough = 10,
    DcsIgnore = 11,
    OscString = 12,
    SosPmApcString = 13,
}

impl State {
    #[inline]
    const fn from_u8(v: u8) -> Self {
        match v & 0x0F {
            0 => Self::Ground,
            1 => Self::Escape,
            2 => Self::EscapeIntermediate,
            3 => Self::CsiEntry,
            4 => Self::CsiParam,
            5 => Self::CsiIntermediate,
            6 => Self::CsiIgnore,
            7 => Self::DcsEntry,
            8 => Self::DcsParam,
            9 => Self::DcsIntermediate,
            10 => Self::DcsPassthrough,
            11 => Self::DcsIgnore,
            12 => Self::OscString,
            _ => Self::SosPmApcString,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum Action {
    None = 0,
    Print = 1,
    Execute = 2,
    Clear = 3,
    Collect = 4,
    CollectPrivate = 5,
    Param = 6,
    EscDispatch = 7,
    CsiDispatch = 8,
    Hook = 9,
    Put = 10,
    OscPut = 11,
    ApcStart = 12,
    ApcPut = 13,
}

impl Action {
    #[inline]
    const fn from_u8(v: u8) -> Self {
        match v >> 4 {
            1 => Self::Print,
            2 => Self::Execute,
            3 => Self::Clear,
            4 => Self::Collect,
            5 => Self::CollectPrivate,
            6 => Self::Param,
            7 => Self::EscDispatch,
            8 => Self::CsiDispatch,
            9 => Self::Hook,
            10 => Self::Put,
            11 => Self::OscPut,
            12 => Self::ApcStart,
            13 => Self::ApcPut,
            _ => Self::None,
        }
    }
}

#[inline]
const fn pack(action: Action, next: State) -> u8 {
    ((action as u8) << 4) | (next as u8)
}

const fn build_transition_table() -> [[u8; 256]; 14] {
    let mut t = [[pack(Action::None, State::Ground); 256]; 14];

    // 1. Default per-state rules before `anywhere` overrides.
    // Ground:
    let mut b = 0usize;
    while b < 256 {
        if (b <= 0x17) || b == 0x19 || (b >= 0x1C && b <= 0x1F) {
            t[State::Ground as usize][b] = pack(Action::Execute, State::Ground);
        } else if (b >= 0x20 && b <= 0x7E) || b >= 0x80 {
            // UTF-8 clean: 0x80..=0xFF are multi-byte UTF-8 lead/continuation bytes, never C1 controls.
            t[State::Ground as usize][b] = pack(Action::Print, State::Ground);
        } else {
            // 0x7F DEL ignored in Ground
            t[State::Ground as usize][b] = pack(Action::None, State::Ground);
        }
        b += 1;
    }

    // Escape:
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if (ub <= 0x17) || ub == 0x19 || (ub >= 0x1C && ub <= 0x1F) {
            pack(Action::Execute, State::Escape)
        } else if ub >= 0x20 && ub <= 0x2F {
            pack(Action::Collect, State::EscapeIntermediate)
        } else if ub == b'P' {
            pack(Action::Clear, State::DcsEntry)
        } else if ub == b'[' {
            pack(Action::Clear, State::CsiEntry)
        } else if ub == b']' {
            pack(Action::None, State::OscString)
        } else if ub == b'X' || ub == b'^' || ub == b'_' {
            pack(Action::ApcStart, State::SosPmApcString)
        } else if ub >= 0x30 && ub <= 0x7E {
            pack(Action::EscDispatch, State::Ground)
        } else {
            pack(Action::None, State::Escape)
        };
        t[State::Escape as usize][b] = entry;
        b += 1;
    }

    // EscapeIntermediate:
    b = 0;
    while b < 256 {
        let entry = if (b <= 0x17) || b == 0x19 || (b >= 0x1C && b <= 0x1F) {
            pack(Action::Execute, State::EscapeIntermediate)
        } else if b >= 0x20 && b <= 0x2F {
            pack(Action::Collect, State::EscapeIntermediate)
        } else if b >= 0x30 && b <= 0x7E {
            pack(Action::EscDispatch, State::Ground)
        } else {
            pack(Action::None, State::EscapeIntermediate)
        };
        t[State::EscapeIntermediate as usize][b] = entry;
        b += 1;
    }

    // CsiEntry:
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if (ub <= 0x17) || ub == 0x19 || (ub >= 0x1C && ub <= 0x1F) {
            pack(Action::Execute, State::CsiEntry)
        } else if ub >= 0x20 && ub <= 0x2F {
            pack(Action::Collect, State::CsiIntermediate)
        } else if (ub >= 0x30 && ub <= 0x39) || ub == b':' || ub == b';' {
            pack(Action::Param, State::CsiParam)
        } else if ub >= 0x3C && ub <= 0x3F {
            pack(Action::CollectPrivate, State::CsiParam)
        } else if ub >= 0x40 && ub <= 0x7E {
            pack(Action::CsiDispatch, State::Ground)
        } else if ub == 0x7F {
            pack(Action::None, State::CsiEntry)
        } else {
            pack(Action::None, State::CsiIgnore)
        };
        t[State::CsiEntry as usize][b] = entry;
        b += 1;
    }

    // CsiParam:
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if (ub <= 0x17) || ub == 0x19 || (ub >= 0x1C && ub <= 0x1F) {
            pack(Action::Execute, State::CsiParam)
        } else if ub >= 0x20 && ub <= 0x2F {
            pack(Action::Collect, State::CsiIntermediate)
        } else if (ub >= 0x30 && ub <= 0x39) || ub == b':' || ub == b';' {
            pack(Action::Param, State::CsiParam)
        } else if ub >= 0x3C && ub <= 0x3F {
            // Second private marker mid-param invalidates CSI per Paul Williams spec!
            pack(Action::None, State::CsiIgnore)
        } else if ub >= 0x40 && ub <= 0x7E {
            pack(Action::CsiDispatch, State::Ground)
        } else if ub == 0x7F {
            pack(Action::None, State::CsiParam)
        } else {
            pack(Action::None, State::CsiIgnore)
        };
        t[State::CsiParam as usize][b] = entry;
        b += 1;
    }

    // CsiIntermediate:
    b = 0;
    while b < 256 {
        let entry = if (b <= 0x17) || b == 0x19 || (b >= 0x1C && b <= 0x1F) {
            pack(Action::Execute, State::CsiIntermediate)
        } else if b >= 0x20 && b <= 0x2F {
            pack(Action::Collect, State::CsiIntermediate)
        } else if b >= 0x30 && b <= 0x3F {
            pack(Action::None, State::CsiIgnore)
        } else if b >= 0x40 && b <= 0x7E {
            pack(Action::CsiDispatch, State::Ground)
        } else if b == 0x7F {
            pack(Action::None, State::CsiIntermediate)
        } else {
            pack(Action::None, State::CsiIgnore)
        };
        t[State::CsiIntermediate as usize][b] = entry;
        b += 1;
    }

    // CsiIgnore:
    b = 0;
    while b < 256 {
        let entry = if (b <= 0x17) || b == 0x19 || (b >= 0x1C && b <= 0x1F) {
            pack(Action::Execute, State::CsiIgnore)
        } else if b >= 0x40 && b <= 0x7E {
            pack(Action::None, State::Ground)
        } else {
            pack(Action::None, State::CsiIgnore)
        };
        t[State::CsiIgnore as usize][b] = entry;
        b += 1;
    }

    // DcsEntry:
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if ub >= 0x20 && ub <= 0x2F {
            pack(Action::Collect, State::DcsIntermediate)
        } else if (ub >= 0x30 && ub <= 0x39) || ub == b':' || ub == b';' {
            pack(Action::Param, State::DcsParam)
        } else if ub >= 0x3C && ub <= 0x3F {
            pack(Action::CollectPrivate, State::DcsParam)
        } else if ub >= 0x40 && ub <= 0x7E {
            pack(Action::Hook, State::DcsPassthrough)
        } else {
            pack(Action::None, State::DcsEntry)
        };
        t[State::DcsEntry as usize][b] = entry;
        b += 1;
    }

    // DcsParam:
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if ub >= 0x20 && ub <= 0x2F {
            pack(Action::Collect, State::DcsIntermediate)
        } else if (ub >= 0x30 && ub <= 0x39) || ub == b':' || ub == b';' {
            pack(Action::Param, State::DcsParam)
        } else if ub >= 0x3C && ub <= 0x3F {
            pack(Action::None, State::DcsIgnore)
        } else if ub >= 0x40 && ub <= 0x7E {
            pack(Action::Hook, State::DcsPassthrough)
        } else {
            pack(Action::None, State::DcsParam)
        };
        t[State::DcsParam as usize][b] = entry;
        b += 1;
    }

    // DcsIntermediate:
    b = 0;
    while b < 256 {
        let entry = if b >= 0x20 && b <= 0x2F {
            pack(Action::Collect, State::DcsIntermediate)
        } else if b >= 0x30 && b <= 0x3F {
            pack(Action::None, State::DcsIgnore)
        } else if b >= 0x40 && b <= 0x7E {
            pack(Action::Hook, State::DcsPassthrough)
        } else {
            pack(Action::None, State::DcsIntermediate)
        };
        t[State::DcsIntermediate as usize][b] = entry;
        b += 1;
    }

    // DcsPassthrough:
    b = 0;
    while b < 256 {
        let entry = if b == 0x7F {
            pack(Action::None, State::DcsPassthrough)
        } else {
            pack(Action::Put, State::DcsPassthrough)
        };
        t[State::DcsPassthrough as usize][b] = entry;
        b += 1;
    }

    // DcsIgnore: absorbs everything until ESC / CAN / SUB.
    b = 0;
    while b < 256 {
        t[State::DcsIgnore as usize][b] = pack(Action::None, State::DcsIgnore);
        b += 1;
    }

    // OscString: BEL (0x07) terminates to Ground (xterm extension); UTF-8 bytes >= 0x20 collected.
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if ub == 0x07 {
            pack(Action::None, State::Ground)
        } else if ub >= 0x20 || ub == b'\t' {
            pack(Action::OscPut, State::OscString)
        } else {
            pack(Action::None, State::OscString)
        };
        t[State::OscString as usize][b] = entry;
        b += 1;
    }

    // SosPmApcString: absorbs Kitty graphics / tmux APC / PM / SOS payloads until ST (ESC \) or BEL.
    b = 0;
    while b < 256 {
        let ub = b as u8;
        let entry = if ub == 0x07 {
            pack(Action::None, State::Ground)
        } else if ub >= 0x20 || ub == b'\t' || ub == b'\n' || ub == b'\r' {
            pack(Action::ApcPut, State::SosPmApcString)
        } else {
            pack(Action::None, State::SosPmApcString)
        };
        t[State::SosPmApcString as usize][b] = entry;
        b += 1;
    }

    // 2. Global `anywhere` transitions (Paul Williams spec):
    //    0x18 (CAN) & 0x1A (SUB) cancel active sequence -> Execute + Ground;
    //    0x1B (ESC) enters Escape (firing state-exit hooks on OscString / DcsPassthrough / SosPmApcString).
    let mut s = 0usize;
    while s < 14 {
        t[s][0x18] = pack(Action::Execute, State::Ground);
        t[s][0x1A] = pack(Action::Execute, State::Ground);
        t[s][0x1B] = pack(Action::Clear, State::Escape);
        s += 1;
    }

    t
}

static TRANSITIONS: [[u8; 256]; 14] = build_transition_table();

/// Single semicolon-delimited parameter group containing `1..=MAX_CSI_SUBS` colon subparameters.
#[derive(Debug, Clone, Copy)]
pub struct CsiGroup {
    pub subs: [Option<u16>; MAX_CSI_SUBS],
    pub len: u8,
}

impl Default for CsiGroup {
    fn default() -> Self {
        Self {
            subs: [None; MAX_CSI_SUBS],
            len: 0,
        }
    }
}

impl CsiGroup {
    #[inline]
    pub fn primary(&self) -> Option<u16> {
        if self.len == 0 {
            None
        } else {
            self.subs[0]
        }
    }

    #[inline]
    pub fn sub(&self, idx: usize) -> Option<u16> {
        if idx < (self.len as usize) && idx < MAX_CSI_SUBS {
            self.subs[idx]
        } else {
            None
        }
    }

    #[inline]
    pub fn has_subparams(&self) -> bool {
        self.len > 1
    }
}

/// Zero-allocation CSI / DCS parameter accumulator supporting ITU T.416 colon subparameters.
#[derive(Debug, Clone)]
pub struct CsiParams {
    groups: [CsiGroup; MAX_CSI_GROUPS],
    len: u8,
    cur_has_digits: bool,
    cur_val: u32,
    started: bool,
    overflowed: bool,
}

impl Default for CsiParams {
    fn default() -> Self {
        Self {
            groups: [CsiGroup::default(); MAX_CSI_GROUPS],
            len: 0,
            cur_has_digits: false,
            cur_val: 0,
            started: false,
            overflowed: false,
        }
    }
}

impl CsiParams {
    pub fn clear(&mut self) {
        self.len = 0;
        self.cur_has_digits = false;
        self.cur_val = 0;
        self.started = false;
        self.overflowed = false;
    }

    fn ensure_current_group(&mut self) -> Option<&mut CsiGroup> {
        if !self.started {
            self.started = true;
            self.groups[0] = CsiGroup::default();
            self.len = 1;
        }
        let idx = (self.len as usize).saturating_sub(1);
        if idx < MAX_CSI_GROUPS && !self.overflowed {
            Some(&mut self.groups[idx])
        } else {
            None
        }
    }

    fn push_byte(&mut self, b: u8) {
        match b {
            b'0'..=b'9' => {
                let _ = self.ensure_current_group();
                self.cur_has_digits = true;
                self.cur_val = self
                    .cur_val
                    .saturating_mul(10)
                    .saturating_add((b - b'0') as u32)
                    .min(u16::MAX as u32);
            }
            b':' => {
                let val = if self.cur_has_digits {
                    Some(self.cur_val as u16)
                } else {
                    None
                };
                self.cur_has_digits = false;
                self.cur_val = 0;
                if let Some(g) = self.ensure_current_group() {
                    let si = g.len as usize;
                    if si < MAX_CSI_SUBS {
                        g.subs[si] = val;
                    }
                    g.len = g.len.saturating_add(1).min(MAX_CSI_SUBS as u8);
                }
            }
            b';' => {
                let val = if self.cur_has_digits {
                    Some(self.cur_val as u16)
                } else {
                    None
                };
                self.cur_has_digits = false;
                self.cur_val = 0;
                if let Some(g) = self.ensure_current_group() {
                    let si = g.len as usize;
                    if si < MAX_CSI_SUBS {
                        g.subs[si] = val;
                    }
                    g.len = g.len.saturating_add(1).min(MAX_CSI_SUBS as u8);
                }
                if (self.len as usize) < MAX_CSI_GROUPS {
                    let next_idx = self.len as usize;
                    self.groups[next_idx] = CsiGroup::default();
                    self.len += 1;
                } else {
                    self.overflowed = true;
                }
            }
            _ => {}
        }
    }

    pub fn finalize(&mut self) {
        if !self.started {
            return;
        }
        let val = if self.cur_has_digits {
            Some(self.cur_val as u16)
        } else {
            None
        };
        self.cur_has_digits = false;
        self.cur_val = 0;
        let idx = (self.len as usize).saturating_sub(1);
        if idx < MAX_CSI_GROUPS && !self.overflowed {
            let g = &mut self.groups[idx];
            let si = g.len as usize;
            if si < MAX_CSI_SUBS {
                g.subs[si] = val;
                g.len += 1;
            }
        }
    }

    #[inline]
    pub fn groups(&self) -> &[CsiGroup] {
        &self.groups[..(self.len as usize)]
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Return 0-indexed parameter `idx` defaulting to `default_val` when omitted or `0` (standard VT nonzero param).
    #[inline]
    pub fn param_nonzero(&self, idx: usize, default_val: usize) -> usize {
        self.groups()
            .get(idx)
            .and_then(CsiGroup::primary)
            .map(|v| v as usize)
            .filter(|&v| v > 0)
            .unwrap_or(default_val)
    }

    /// Return 0-indexed parameter `idx` defaulting to `default_val` only when omitted (`0` is preserved).
    #[inline]
    pub fn param_or(&self, idx: usize, default_val: usize) -> usize {
        self.groups()
            .get(idx)
            .and_then(CsiGroup::primary)
            .map(|v| v as usize)
            .unwrap_or(default_val)
    }
}

pub trait VtActionSink {
    fn print(&mut self, ch: char);
    fn execute(&mut self, c0: u8);
    fn esc_dispatch(&mut self, intermediates: &[u8], final_byte: u8);
    fn csi_dispatch(
        &mut self,
        private_marker: Option<u8>,
        intermediates: &[u8],
        params: &CsiParams,
        final_byte: u8,
    );
    fn osc_dispatch(&mut self, raw_utf8: &[u8]);
    fn dcs_hook(
        &mut self,
        private_marker: Option<u8>,
        intermediates: &[u8],
        params: &CsiParams,
        final_byte: u8,
    );
    fn dcs_put(&mut self, byte: u8);
    fn dcs_unhook(&mut self);
    fn apc_dispatch(&mut self, kind: u8, payload: &[u8]);
}

pub struct VtParser {
    state: State,
    private_marker: Option<u8>,
    intermediates: [u8; MAX_INTERMEDIATES],
    inter_len: u8,
    inter_overflow: bool,
    params: CsiParams,
    osc_buf: Vec<u8>,
    apc_kind: u8,
    apc_buf: Vec<u8>,
    dcs_hooked: bool,
    dcs_bytes: usize,
    utf8_buf: [u8; 4],
    utf8_len: u8,
    utf8_need: u8,
}

impl Default for VtParser {
    fn default() -> Self {
        Self::new()
    }
}

impl VtParser {
    pub fn new() -> Self {
        Self {
            state: State::Ground,
            private_marker: None,
            intermediates: [0; MAX_INTERMEDIATES],
            inter_len: 0,
            inter_overflow: false,
            params: CsiParams::default(),
            osc_buf: Vec::with_capacity(128),
            apc_kind: 0,
            apc_buf: Vec::new(),
            dcs_hooked: false,
            dcs_bytes: 0,
            utf8_buf: [0; 4],
            utf8_len: 0,
            utf8_need: 0,
        }
    }

    pub fn state(&self) -> State {
        self.state
    }

    pub fn reset(&mut self) {
        self.state = State::Ground;
        self.clear_seq();
        self.osc_buf.clear();
        self.apc_buf.clear();
        self.dcs_hooked = false;
        self.dcs_bytes = 0;
        self.utf8_len = 0;
        self.utf8_need = 0;
    }

    #[inline]
    fn clear_seq(&mut self) {
        self.private_marker = None;
        self.inter_len = 0;
        self.inter_overflow = false;
        self.params.clear();
    }

    #[inline]
    pub fn feed<S: VtActionSink>(&mut self, bytes: &[u8], sink: &mut S) {
        for &b in bytes {
            self.advance(b, sink);
        }
    }

    #[inline]
    pub fn advance<S: VtActionSink>(&mut self, b: u8, sink: &mut S) {
        let old_state = self.state;
        let packed = TRANSITIONS[old_state as usize][b as usize];
        let action = Action::from_u8(packed);
        let next_state = State::from_u8(packed);

        // Flush incomplete UTF-8 sequence with U+FFFD if an escape or C0 control interrupts Ground.
        if self.utf8_len > 0 && !matches!(action, Action::Print | Action::None) {
            self.utf8_len = 0;
            self.utf8_need = 0;
            sink.print('\u{FFFD}');
        }

        if old_state != next_state {
            let cancelled = b == 0x18 || b == 0x1A;
            match old_state {
                State::OscString => {
                    if !cancelled {
                        sink.osc_dispatch(&self.osc_buf);
                    }
                    self.osc_buf.clear();
                }
                State::DcsPassthrough => {
                    if self.dcs_hooked {
                        if !cancelled {
                            sink.dcs_unhook();
                        }
                        self.dcs_hooked = false;
                    }
                    self.dcs_bytes = 0;
                }
                State::SosPmApcString => {
                    if !cancelled {
                        sink.apc_dispatch(self.apc_kind, &self.apc_buf);
                    }
                    self.apc_buf.clear();
                }
                _ => {}
            }
            match next_state {
                State::OscString => self.osc_buf.clear(),
                State::DcsEntry => {
                    self.clear_seq();
                    self.dcs_hooked = false;
                    self.dcs_bytes = 0;
                }
                State::CsiEntry => self.clear_seq(),
                _ => {}
            }
        }

        match action {
            Action::None => {}
            Action::Print => self.feed_utf8_byte(b, sink),
            Action::Execute => {
                if b != 0x18 && b != 0x1A {
                    sink.execute(b);
                }
            }
            Action::Clear => self.clear_seq(),
            Action::Collect => {
                let idx = self.inter_len as usize;
                if idx < MAX_INTERMEDIATES {
                    self.intermediates[idx] = b;
                    self.inter_len += 1;
                } else {
                    self.inter_overflow = true;
                }
            }
            Action::CollectPrivate => {
                self.private_marker = Some(b);
            }
            Action::Param => {
                self.params.push_byte(b);
            }
            Action::EscDispatch => {
                if !self.inter_overflow {
                    let inter = &self.intermediates[..(self.inter_len as usize)];
                    sink.esc_dispatch(inter, b);
                }
                self.clear_seq();
            }
            Action::CsiDispatch => {
                if !self.inter_overflow {
                    self.params.finalize();
                    let inter = &self.intermediates[..(self.inter_len as usize)];
                    sink.csi_dispatch(self.private_marker, inter, &self.params, b);
                }
                self.clear_seq();
            }
            Action::Hook => {
                if !self.inter_overflow {
                    self.params.finalize();
                    let inter = &self.intermediates[..(self.inter_len as usize)];
                    self.dcs_hooked = true;
                    self.dcs_bytes = 0;
                    sink.dcs_hook(self.private_marker, inter, &self.params, b);
                }
            }
            Action::Put => {
                if self.dcs_hooked && self.dcs_bytes < MAX_DCS_BYTES {
                    self.dcs_bytes += 1;
                    sink.dcs_put(b);
                }
            }
            Action::OscPut => {
                if self.osc_buf.len() < MAX_OSC_BYTES {
                    self.osc_buf.push(b);
                }
            }
            Action::ApcStart => {
                self.apc_kind = b;
                self.apc_buf.clear();
            }
            Action::ApcPut => {
                if self.apc_buf.len() < MAX_APC_BYTES {
                    self.apc_buf.push(b);
                }
            }
        }

        self.state = next_state;
    }

    /// WHATWG / Unicode Table 3-7 compliant streaming UTF-8 decoder:
    /// emits `U+FFFD` for maximal invalid subparts without swallowing the subsequent valid byte.
    #[inline]
    fn feed_utf8_byte<S: VtActionSink>(&mut self, b: u8, sink: &mut S) {
        if self.utf8_len == 0 {
            if b < 0x80 {
                sink.print(b as char);
                return;
            }
            let need = match b {
                0xC2..=0xDF => 2,
                0xE0..=0xEF => 3,
                0xF0..=0xF4 => 4,
                _ => {
                    sink.print('\u{FFFD}');
                    return;
                }
            };
            self.utf8_buf[0] = b;
            self.utf8_len = 1;
            self.utf8_need = need;
            return;
        }

        let valid_cont = if self.utf8_len == 1 {
            match self.utf8_buf[0] {
                0xE0 => (0xA0..=0xBF).contains(&b),
                0xED => (0x80..=0x9F).contains(&b),
                0xF0 => (0x90..=0xBF).contains(&b),
                0xF4 => (0x80..=0x8F).contains(&b),
                _ => (0x80..=0xBF).contains(&b),
            }
        } else {
            (0x80..=0xBF).contains(&b)
        };

        if !valid_cont {
            self.utf8_len = 0;
            self.utf8_need = 0;
            sink.print('\u{FFFD}');
            // Re-feed `b` as a fresh lead/ASCII byte per WHATWG maximal-subpart rule.
            self.feed_utf8_byte(b, sink);
            return;
        }

        let idx = self.utf8_len as usize;
        self.utf8_buf[idx] = b;
        self.utf8_len += 1;

        if self.utf8_len == self.utf8_need {
            let slice = &self.utf8_buf[..(self.utf8_len as usize)];
            let ch = std::str::from_utf8(slice)
                .ok()
                .and_then(|s| s.chars().next())
                .unwrap_or('\u{FFFD}');
            self.utf8_len = 0;
            self.utf8_need = 0;
            sink.print(ch);
        }
    }
}
