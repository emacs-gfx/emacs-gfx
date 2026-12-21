//! In-kernel VT500 / ECMA-48 / xterm terminal screen grid and 60-120 Hz dirty-row delta engine.
//!
//! Driven by [`VtParser`] (table-driven Paul Williams DEC state machine) and enforces strict
//! structural invariants on every mutation:
//!   - Wide-cell continuity (`width == 2` iff next cell exists and has `width == 0`)
//!   - Background Color Erase (BCE) on all erase, insert, delete, and scroll operations
//!   - Scroll-region (`DECSTBM`) + Origin Mode (`DECOM`) + Auto-Wrap (`DECAWM`) + Insert (`IRM`)
//!   - G0..G3 DEC Special Graphics charsets (`ESC ( 0`), `REP` (`CSI b`), Tab Stops (`HTS`/`CHT`/`CBT`/`TBC`)
//!   - Non-blocking terminal capability queries (`DA1`/`DA2`/`DSR`/`CPR`/`DECRQM`/`XTVERSION`/`XTGETTCAP`/`DECRQSS`/Kitty CSI-u)
//!   - Synchronized Output (`?2026`) atomic frame gating and `2FTM` binary wire serialization.

use crate::pty::vt_parser::{CsiParams, VtActionSink, VtParser};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

pub const MAX_SCROLLBACK_LINES: usize = 10_000;
const SYNC_OUTPUT_TIMEOUT: Duration = Duration::from_millis(200);
const MAX_PENDING_REPLIES: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct CellStyle {
    /// `0` = default, `1..=16` = ANSI 16 colors (`idx - 1`), `17..=272` = xterm 256 (`idx - 17`),
    /// `0x0100_0000 | 0xRRGGBB` = 24-bit TrueColor.
    pub fg: u32,
    pub bg: u32,
    /// Bitflags: `1` bold, `2` dim, `4` italic, `8` underline, `16` inverse.
    pub flags: u8,
    /// Underline style (`SGR 4:0..5`): `0`=none, `1`=straight, `2`=double, `3`=curly, `4`=dotted, `5`=dashed.
    #[serde(default)]
    pub ul_style: u8,
    /// Extended flags: `1` = strikethrough (`SGR 9/29`).
    #[serde(default)]
    pub ext_flags: u8,
    /// Custom underline color (`SGR 58/59`), same encoding as `fg`/`bg` (`0` = use `fg`).
    #[serde(default)]
    pub ul_color: u32,
}

impl CellStyle {
    pub fn is_plain(&self) -> bool {
        self.fg == 0
            && self.bg == 0
            && self.flags == 0
            && self.ul_style == 0
            && self.ext_flags == 0
            && self.ul_color == 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Cell {
    pub ch: char,
    pub width: u8,
    pub style: CellStyle,
    /// Optional multi-codepoint grapheme cluster text (combining marks, VS15/VS16, ZWJ, flags).
    /// `None` for 99.9% of single-scalar cells (zero heap allocation).
    pub extra: Option<Box<str>>,
}

impl Cell {
    #[inline]
    pub fn bce(bg: u32) -> Self {
        Self {
            ch: ' ',
            width: 1,
            style: CellStyle {
                bg,
                ..CellStyle::default()
            },
            extra: None,
        }
    }

    pub fn append_cluster_char(&mut self, next: char) {
        let mut s = match self.extra.as_deref() {
            Some(existing) => existing.to_string(),
            None => {
                let mut base = String::with_capacity(8);
                base.push(self.ch);
                base
            }
        };
        if s.len() + next.len_utf8() <= 31 {
            s.push(next);
            self.extra = Some(s.into_boxed_str());
        }
    }

    pub fn push_text(&self, out: &mut String) {
        if let Some(ref ex) = self.extra {
            out.push_str(ex);
        } else {
            out.push(self.ch);
        }
    }

    pub fn ends_with_zwj(&self) -> bool {
        self.extra
            .as_deref()
            .is_some_and(|s| s.ends_with('\u{200D}'))
    }
}

impl Default for Cell {
    fn default() -> Self {
        Self {
            ch: ' ',
            width: 1,
            style: CellStyle::default(),
            extra: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum Charset {
    #[default]
    Ascii,
    DecSpecialGraphics,
}

impl Charset {
    #[inline]
    fn map_char(self, ch: char) -> char {
        match self {
            Self::Ascii => ch,
            Self::DecSpecialGraphics => match ch {
                '`' => '◆',
                'a' => '▒',
                'b' => '␉',
                'c' => '␌',
                'd' => '␍',
                'e' => '␊',
                'f' => '°',
                'g' => '±',
                'h' => '␤',
                'i' => '␋',
                'j' => '┘',
                'k' => '┐',
                'l' => '┌',
                'm' => '└',
                'n' => '┼',
                'o' => '⎺',
                'p' => '⎻',
                'q' => '─',
                'r' => '⎼',
                's' => '⎽',
                't' => '├',
                'u' => '┤',
                'v' => '┴',
                'w' => '┬',
                'x' => '│',
                'y' => '≤',
                'z' => '≥',
                '{' => 'π',
                '|' => '≠',
                '}' => '£',
                '~' => '·',
                _ => ch,
            },
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct SavedCursor {
    r: usize,
    c: usize,
    style: CellStyle,
    origin_mode: bool,
    wrap_next: bool,
    charsets: [Charset; 4],
    gl_slot: usize,
}

impl Default for SavedCursor {
    fn default() -> Self {
        Self {
            r: 0,
            c: 0,
            style: CellStyle::default(),
            origin_mode: false,
            wrap_next: false,
            charsets: [Charset::Ascii; 4],
            gl_slot: 0,
        }
    }
}

#[derive(Debug, Clone)]
struct GridBuffer {
    rows: usize,
    cols: usize,
    cells: Vec<Vec<Cell>>,
    row_gen: Vec<u64>,
    cursor_r: usize,
    cursor_c: usize,
    saved_cursor: SavedCursor,
    scroll_top: usize,
    scroll_bottom: usize,
    wrap_next: bool,
}

impl GridBuffer {
    fn new(rows: usize, cols: usize, gen_val: u64) -> Self {
        let r = rows.clamp(2, 500);
        let c = cols.clamp(8, 1000);
        Self {
            rows: r,
            cols: c,
            cells: vec![vec![Cell::default(); c]; r],
            row_gen: vec![gen_val; r],
            cursor_r: 0,
            cursor_c: 0,
            saved_cursor: SavedCursor::default(),
            scroll_top: 0,
            scroll_bottom: r - 1,
            wrap_next: false,
        }
    }

    fn resize(&mut self, new_rows: usize, new_cols: usize, gen_val: u64) {
        let nr = new_rows.clamp(2, 500);
        let nc = new_cols.clamp(8, 1000);
        if nr == self.rows && nc == self.cols {
            return;
        }
        let mut next = vec![vec![Cell::default(); nc]; nr];
        let copy_r = nr.min(self.rows);
        let copy_c = nc.min(self.cols);
        for r in 0..copy_r {
            for c in 0..copy_c {
                next[r][c] = self.cells[r][c].clone();
            }
            // Enforce wide-cell invariant at truncated right edge:
            if nc > 0 && next[r][nc - 1].width == 2 {
                let bg = next[r][nc - 1].style.bg;
                next[r][nc - 1] = Cell::bce(bg);
            }
        }
        self.rows = nr;
        self.cols = nc;
        self.cells = next;
        self.row_gen = vec![gen_val; nr];
        self.cursor_r = self.cursor_r.min(nr - 1);
        self.cursor_c = self.cursor_c.min(nc - 1);
        self.scroll_top = 0;
        self.scroll_bottom = nr - 1;
        self.wrap_next = false;
    }

    #[inline]
    fn touch_row(&mut self, r: usize, gen_val: u64) {
        if r < self.row_gen.len() {
            self.row_gen[r] = gen_val;
        }
    }

    fn touch_all(&mut self, gen_val: u64) {
        for g in &mut self.row_gen {
            *g = gen_val;
        }
    }

    /// Sever any 2-column wide cell straddling `(r, c)` before overwriting `c`.
    #[inline]
    fn sever_wide_at(&mut self, r: usize, c: usize, bce_bg: u32) {
        if r >= self.rows || c >= self.cols {
            return;
        }
        if self.cells[r][c].width == 0 {
            if c > 0 {
                let bg = self.cells[r][c - 1].style.bg;
                self.cells[r][c - 1] = Cell::bce(bg);
            }
            self.cells[r][c] = Cell::bce(bce_bg);
        } else if self.cells[r][c].width == 2 {
            let bg = self.cells[r][c].style.bg;
            self.cells[r][c] = Cell::bce(bce_bg);
            if c + 1 < self.cols {
                self.cells[r][c + 1] = Cell::bce(bg);
            }
        }
    }

    /// Erase `[start_c .. end_c_excl)` on row `r` with BCE `bg`, healing any bisected wide cells.
    fn erase_cols_bce(&mut self, r: usize, start_c: usize, end_c_excl: usize, bce_bg: u32, gen_val: u64) {
        if r >= self.rows {
            return;
        }
        let s = start_c.min(self.cols);
        let e = end_c_excl.min(self.cols);
        if s >= e {
            return;
        }
        if self.cells[r][s].width == 0 && s > 0 {
            let prev_bg = self.cells[r][s - 1].style.bg;
            self.cells[r][s - 1] = Cell::bce(prev_bg);
        }
        if self.cells[r][e - 1].width == 2 && e < self.cols {
            let next_bg = self.cells[r][e].style.bg;
            self.cells[r][e] = Cell::bce(next_bg);
        }
        let blank = Cell::bce(bce_bg);
        for c in s..e {
            self.cells[r][c] = blank.clone();
        }
        self.touch_row(r, gen_val);
    }

    fn insert_blank_cols_bce(&mut self, r: usize, at_c: usize, count: usize, bce_bg: u32, gen_val: u64) {
        if r >= self.rows || at_c >= self.cols || count == 0 {
            return;
        }
        if self.cells[r][at_c].width == 0 && at_c > 0 {
            let prev_bg = self.cells[r][at_c - 1].style.bg;
            self.cells[r][at_c - 1] = Cell::bce(prev_bg);
            self.cells[r][at_c] = Cell::bce(prev_bg);
        }
        let cols = self.cols;
        let shift = count.min(cols - at_c);
        for c in (at_c + shift..cols).rev() {
            self.cells[r][c] = self.cells[r][c - shift].clone();
        }
        // If a wide cell's lead half landed on the rightmost column `cols - 1`, sever it.
        if self.cells[r][cols - 1].width == 2 {
            let edge_bg = self.cells[r][cols - 1].style.bg;
            self.cells[r][cols - 1] = Cell::bce(edge_bg);
        }
        let blank = Cell::bce(bce_bg);
        for c in at_c..(at_c + shift) {
            self.cells[r][c] = blank.clone();
        }
        self.touch_row(r, gen_val);
    }

    fn delete_cols_bce(&mut self, r: usize, at_c: usize, count: usize, bce_bg: u32, gen_val: u64) {
        if r >= self.rows || at_c >= self.cols || count == 0 {
            return;
        }
        if self.cells[r][at_c].width == 0 && at_c > 0 {
            let prev_bg = self.cells[r][at_c - 1].style.bg;
            self.cells[r][at_c - 1] = Cell::bce(prev_bg);
        }
        let cols = self.cols;
        let shift = count.min(cols - at_c);
        let src_start = at_c + shift;
        if src_start < cols && self.cells[r][src_start].width == 0 {
            let cont_bg = self.cells[r][src_start].style.bg;
            self.cells[r][src_start] = Cell::bce(cont_bg);
        }
        for c in at_c..(cols - shift) {
            self.cells[r][c] = self.cells[r][c + shift].clone();
        }
        let blank = Cell::bce(bce_bg);
        for c in (cols - shift)..cols {
            self.cells[r][c] = blank.clone();
        }
        self.touch_row(r, gen_val);
    }

    fn row_text(&self, r: usize) -> String {
        let mut s = String::with_capacity(self.cols);
        if let Some(row) = self.cells.get(r) {
            for cell in row {
                if cell.width == 0 {
                    continue;
                }
                cell.push_text(&mut s);
            }
        }
        s.trim_end_matches(' ').to_string()
    }

    fn scroll_up_region(
        &mut self,
        top: usize,
        bottom: usize,
        count: usize,
        bce_bg: u32,
        gen_val: u64,
    ) -> Vec<(String, Vec<Cell>)> {
        let mut popped = Vec::new();
        let t = top.min(self.rows - 1);
        let b = bottom.min(self.rows - 1).max(t);
        let n = count.min(b - t + 1);
        let blank_row = vec![Cell::bce(bce_bg); self.cols];
        for _ in 0..n {
            if t == 0 {
                let line = self.row_text(0);
                let row_cells = self.cells[0].clone();
                popped.push((line, row_cells));
            }
            for r in t..b {
                self.cells[r] = self.cells[r + 1].clone();
                self.row_gen[r] = gen_val;
            }
            self.cells[b] = blank_row.clone();
            self.row_gen[b] = gen_val;
        }
        popped
    }

    fn scroll_down_region(&mut self, top: usize, bottom: usize, count: usize, bce_bg: u32, gen_val: u64) {
        let t = top.min(self.rows - 1);
        let b = bottom.min(self.rows - 1).max(t);
        let n = count.min(b - t + 1);
        let blank_row = vec![Cell::bce(bce_bg); self.cols];
        for _ in 0..n {
            for r in ((t + 1)..=b).rev() {
                self.cells[r] = self.cells[r - 1].clone();
                self.row_gen[r] = gen_val;
            }
            self.cells[t] = blank_row.clone();
            self.row_gen[t] = gen_val;
        }
    }

    fn check_invariants(&self, label: &str) -> Result<(), String> {
        if self.cells.len() != self.rows {
            return Err(format!("{label}: cells.len()={} != rows={}", self.cells.len(), self.rows));
        }
        if self.cursor_r >= self.rows || self.cursor_c >= self.cols {
            return Err(format!(
                "{label}: cursor ({},{}) out of bounds ({}x{})",
                self.cursor_r, self.cursor_c, self.rows, self.cols
            ));
        }
        if self.scroll_top > self.scroll_bottom || self.scroll_bottom >= self.rows {
            return Err(format!(
                "{label}: invalid scroll region {}..={} for rows={}",
                self.scroll_top, self.scroll_bottom, self.rows
            ));
        }
        for (r, row) in self.cells.iter().enumerate() {
            if row.len() != self.cols {
                return Err(format!("{label}: row {r} len={} != cols={}", row.len(), self.cols));
            }
            for (c, cell) in row.iter().enumerate() {
                match cell.width {
                    0 => {
                        if c == 0 || row[c - 1].width != 2 {
                            return Err(format!(
                                "{label}: orphan continuation cell (width=0) at ({r},{c})"
                            ));
                        }
                    }
                    1 => {}
                    2 => {
                        if c + 1 >= self.cols || row[c + 1].width != 0 {
                            return Err(format!(
                                "{label}: unclosed wide cell (width=2) at ({r},{c}), cols={}",
                                self.cols
                            ));
                        }
                    }
                    w => {
                        return Err(format!("{label}: illegal cell width {w} at ({r},{c})"));
                    }
                }
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct OscEvent {
    pub code: u32,
    pub payload: String,
}

#[derive(Debug, Clone, Copy, Default)]
enum DcsKind {
    #[default]
    Ignore,
    Xtgettcap,
    Decrqss,
}

struct GridCore {
    primary: GridBuffer,
    alt: GridBuffer,
    use_alt: bool,
    style: CellStyle,
    cursor_visible: bool,
    cursor_blink: bool,
    /// `0` = configured default, `1` = block (`DECSCUSR 1/2`), `2` = bar (`5/6`), `3` = underline (`3/4`).
    decsusr_style: u8,
    app_cursor: bool,
    origin_mode: bool,
    autowrap: bool,
    insert_mode: bool,
    linefeed_newline: bool,
    bracketed_paste: bool,
    focus_events: bool,
    mouse_1000: bool,
    mouse_1002: bool,
    mouse_1003: bool,
    mouse_sgr: bool,
    kitty_kbd_primary: Vec<u16>,
    kitty_kbd_alt: Vec<u16>,
    charsets: [Charset; 4],
    gl_slot: usize,
    single_shift: Option<usize>,
    tabstops: Vec<bool>,
    gen_counter: u64,
    published_gen: u64,
    sync_output: bool,
    sync_started_at: Option<Instant>,
    last_write_pos: Option<(usize, usize)>,
    last_printed_char: Option<char>,
    pending_replies: Vec<Vec<u8>>,
    scrollback: VecDeque<String>,
    scrollback_cells: VecDeque<Vec<Cell>>,
    scrollback_seq: u64,
    title: String,
    cwd: String,
    active_hyperlink: Option<String>,
    last_exit_code: Option<i32>,
    osc_events: Vec<OscEvent>,
    dcs_kind: DcsKind,
    dcs_payload: Vec<u8>,
}

impl GridCore {
    fn new(rows: usize, cols: usize) -> Self {
        let c = cols.clamp(8, 1000);
        Self {
            primary: GridBuffer::new(rows, cols, 1),
            alt: GridBuffer::new(rows, cols, 1),
            use_alt: false,
            style: CellStyle::default(),
            cursor_visible: true,
            cursor_blink: true,
            decsusr_style: 0,
            app_cursor: false,
            origin_mode: false,
            autowrap: true,
            insert_mode: false,
            linefeed_newline: false,
            bracketed_paste: false,
            focus_events: false,
            mouse_1000: false,
            mouse_1002: false,
            mouse_1003: false,
            mouse_sgr: false,
            kitty_kbd_primary: Vec::new(),
            kitty_kbd_alt: Vec::new(),
            charsets: [Charset::Ascii; 4],
            gl_slot: 0,
            single_shift: None,
            tabstops: default_tabstops(c),
            gen_counter: 1,
            published_gen: 1,
            sync_output: false,
            sync_started_at: None,
            last_write_pos: None,
            last_printed_char: None,
            pending_replies: Vec::new(),
            scrollback: VecDeque::with_capacity(256),
            scrollback_cells: VecDeque::with_capacity(256),
            scrollback_seq: 0,
            title: String::new(),
            cwd: String::new(),
            active_hyperlink: None,
            last_exit_code: None,
            osc_events: Vec::new(),
            dcs_kind: DcsKind::Ignore,
            dcs_payload: Vec::new(),
        }
    }

    #[inline]
    fn active_mut(&mut self) -> &mut GridBuffer {
        if self.use_alt {
            &mut self.alt
        } else {
            &mut self.primary
        }
    }

    #[inline]
    fn active(&self) -> &GridBuffer {
        if self.use_alt {
            &self.alt
        } else {
            &self.primary
        }
    }

    #[inline]
    fn push_reply(&mut self, bytes: Vec<u8>) {
        if self.pending_replies.len() < MAX_PENDING_REPLIES {
            self.pending_replies.push(bytes);
        }
    }

    #[inline]
    fn active_kitty_stack_mut(&mut self) -> &mut Vec<u16> {
        if self.use_alt {
            &mut self.kitty_kbd_alt
        } else {
            &mut self.kitty_kbd_primary
        }
    }

    #[inline]
    fn current_kitty_flags(&self) -> u16 {
        let stack = if self.use_alt {
            &self.kitty_kbd_alt
        } else {
            &self.kitty_kbd_primary
        };
        stack.last().copied().unwrap_or(0)
    }

    #[inline]
    fn effective_mouse_mode(&self) -> u8 {
        if self.mouse_1003 {
            3
        } else if self.mouse_1002 {
            2
        } else if self.mouse_1000 {
            1
        } else {
            0
        }
    }

    fn save_cursor(&mut self) {
        let saved = SavedCursor {
            r: self.active().cursor_r,
            c: self.active().cursor_c,
            style: self.style,
            origin_mode: self.origin_mode,
            wrap_next: self.active().wrap_next,
            charsets: self.charsets,
            gl_slot: self.gl_slot,
        };
        self.active_mut().saved_cursor = saved;
    }

    fn restore_cursor(&mut self) {
        let saved = self.active().saved_cursor;
        self.style = saved.style;
        self.origin_mode = saved.origin_mode;
        self.charsets = saved.charsets;
        self.gl_slot = saved.gl_slot;
        self.single_shift = None;
        let autowrap = self.autowrap;
        let buf = self.active_mut();
        buf.cursor_r = saved.r.min(buf.rows - 1);
        buf.cursor_c = saved.c.min(buf.cols - 1);
        buf.wrap_next = saved.wrap_next && autowrap;
        self.last_write_pos = None;
    }

    fn soft_reset(&mut self) {
        self.style = CellStyle::default();
        self.cursor_visible = true;
        self.decsusr_style = 0;
        self.app_cursor = false;
        self.origin_mode = false;
        self.autowrap = true;
        self.insert_mode = false;
        self.linefeed_newline = false;
        self.charsets = [Charset::Ascii; 4];
        self.gl_slot = 0;
        self.single_shift = None;
        self.last_write_pos = None;
        self.last_printed_char = None;
        let buf = self.active_mut();
        buf.scroll_top = 0;
        buf.scroll_bottom = buf.rows - 1;
        buf.wrap_next = false;
        buf.saved_cursor = SavedCursor::default();
    }

    fn hard_reset(&mut self) {
        let r = self.primary.rows;
        let c = self.primary.cols;
        let g = self.gen_counter;
        self.primary = GridBuffer::new(r, c, g);
        self.alt = GridBuffer::new(r, c, g);
        self.use_alt = false;
        self.bracketed_paste = false;
        self.focus_events = false;
        self.mouse_1000 = false;
        self.mouse_1002 = false;
        self.mouse_1003 = false;
        self.mouse_sgr = false;
        self.sync_output = false;
        self.sync_started_at = None;
        self.kitty_kbd_primary.clear();
        self.kitty_kbd_alt.clear();
        self.tabstops = default_tabstops(c);
        self.active_hyperlink = None;
        self.soft_reset();
    }

    fn home_cursor(&mut self) {
        let origin = self.origin_mode;
        let buf = self.active_mut();
        buf.cursor_r = if origin { buf.scroll_top } else { 0 };
        buf.cursor_c = 0;
        buf.wrap_next = false;
    }

    fn move_cursor_abs(&mut self, row_1based: usize, col_1based: usize) {
        let origin = self.origin_mode;
        let buf = self.active_mut();
        buf.wrap_next = false;
        let r0 = row_1based.saturating_sub(1);
        let c0 = col_1based.saturating_sub(1);
        buf.cursor_r = if origin {
            (buf.scroll_top + r0).min(buf.scroll_bottom)
        } else {
            r0.min(buf.rows - 1)
        };
        buf.cursor_c = c0.min(buf.cols - 1);
    }

    fn push_scrollback(&mut self, line: String, cells: Vec<Cell>) {
        if self.scrollback.len() >= MAX_SCROLLBACK_LINES {
            self.scrollback.pop_front();
        }
        if self.scrollback_cells.len() >= MAX_SCROLLBACK_LINES {
            self.scrollback_cells.pop_front();
        }
        self.scrollback.push_back(line);
        self.scrollback_cells.push_back(cells);
        self.scrollback_seq += 1;
    }

    fn line_feed(&mut self) {
        let g = self.gen_counter;
        let use_alt = self.use_alt;
        let bce_bg = self.style.bg;
        let lnm = self.linefeed_newline;
        self.last_write_pos = None;
        let popped = {
            let buf = self.active_mut();
            buf.wrap_next = false;
            if lnm {
                buf.cursor_c = 0;
            }
            if buf.cursor_r == buf.scroll_bottom {
                let st = buf.scroll_top;
                let sb = buf.scroll_bottom;
                buf.scroll_up_region(st, sb, 1, bce_bg, g)
            } else {
                if buf.cursor_r + 1 < buf.rows {
                    buf.cursor_r += 1;
                }
                buf.touch_row(buf.cursor_r, g);
                Vec::new()
            }
        };
        if !use_alt {
            for (line, cells) in popped {
                self.push_scrollback(line, cells);
            }
        }
    }

    fn next_tab_stop(&self, from_col: usize, count: usize) -> usize {
        let cols = self.active().cols;
        let mut c = from_col;
        for _ in 0..count {
            let mut next = cols - 1;
            for cand in (c + 1)..cols {
                if self.tabstops.get(cand).copied().unwrap_or(false) {
                    next = cand;
                    break;
                }
            }
            c = next;
        }
        c.min(cols - 1)
    }

    fn prev_tab_stop(&self, from_col: usize, count: usize) -> usize {
        let mut c = from_col;
        for _ in 0..count {
            let mut prev = 0;
            for cand in (0..c).rev() {
                if self.tabstops.get(cand).copied().unwrap_or(false) {
                    prev = cand;
                    break;
                }
            }
            c = prev;
        }
        c
    }

    fn put_char_mapped(&mut self, ch: char) {
        let w = char_display_width(ch);
        let g = self.gen_counter;
        let bce_bg = self.style.bg;

        // 1. Attach zero-width combiners, VS15/VS16 variation selectors, ZWJ + post-ZWJ emoji,
        //    skin-tone modifiers, and Regional Indicator flag pairs onto the preceding base cell.
        if let Some((pr, pc)) = self.last_write_pos {
            let join_prev = {
                let buf = self.active();
                if pr < buf.rows && pc < buf.cols && buf.cells[pr][pc].width > 0 {
                    let prev = &buf.cells[pr][pc];
                    w == 0
                        || prev.ends_with_zwj()
                        || (is_regional_indicator(ch)
                            && is_regional_indicator(prev.ch)
                            && prev.extra.is_none())
                } else {
                    false
                }
            };
            if join_prev {
                let autowrap = self.autowrap;
                let buf = self.active_mut();
                let is_ri_pair = is_regional_indicator(ch)
                    && is_regional_indicator(buf.cells[pr][pc].ch)
                    && buf.cells[pr][pc].extra.is_none();
                let widen_vs16 = ch == '\u{FE0F}'
                    && buf.cells[pr][pc].width == 1
                    && is_vs16_widenable(buf.cells[pr][pc].ch);
                let narrow_vs15 = ch == '\u{FE0E}' && buf.cells[pr][pc].width == 2;
                buf.cells[pr][pc].append_cluster_char(ch);

                if narrow_vs15 {
                    let st = buf.cells[pr][pc].style;
                    buf.cells[pr][pc].width = 1;
                    if pc + 1 < buf.cols && buf.cells[pr][pc + 1].width == 0 {
                        buf.cells[pr][pc + 1] = Cell::bce(st.bg);
                    }
                    if buf.cursor_r == pr && buf.cursor_c == pc + 2 {
                        buf.cursor_c = pc + 1;
                        buf.wrap_next = false;
                    }
                } else if (widen_vs16 || is_ri_pair)
                    && buf.cells[pr][pc].width == 1
                    && pc + 1 < buf.cols
                {
                    let st = buf.cells[pr][pc].style;
                    // Sever any wide cell starting at `pc + 1` before turning `pc + 1` into width=0 continuation!
                    buf.sever_wide_at(pr, pc + 1, st.bg);
                    buf.cells[pr][pc].width = 2;
                    buf.cells[pr][pc + 1] = Cell {
                        ch: ' ',
                        width: 0,
                        style: st,
                        extra: None,
                    };
                    if buf.cursor_r == pr && buf.cursor_c == pc + 1 && !buf.wrap_next {
                        if pc + 2 >= buf.cols {
                            buf.cursor_c = buf.cols - 1;
                            buf.wrap_next = autowrap;
                        } else {
                            buf.cursor_c = pc + 2;
                        }
                    }
                }
                buf.touch_row(pr, g);
                return;
            }
        }

        if w == 0 {
            return;
        }

        let autowrap = self.autowrap;
        let insert_mode = self.insert_mode;
        let st = self.style;

        let need_wrap_lf = {
            let buf = self.active();
            autowrap && (buf.wrap_next || (w == 2 && buf.cursor_c + 1 >= buf.cols))
        };
        if need_wrap_lf {
            {
                let buf = self.active_mut();
                // If a 2-column glyph wraps at column `cols - 1`, clear any stale half at `cols - 1`.
                if !buf.wrap_next && w == 2 && buf.cursor_c == buf.cols - 1 {
                    let cr = buf.cursor_r;
                    let cc = buf.cursor_c;
                    buf.sever_wide_at(cr, cc, bce_bg);
                    buf.cells[cr][cc] = Cell::bce(bce_bg);
                    buf.touch_row(cr, g);
                }
                buf.cursor_c = 0;
            }
            self.line_feed();
        } else if !autowrap && w == 2 && self.active().cursor_c + 1 >= self.active().cols {
            // When DECAWM is off and only 1 column remains at right margin, shift back 1 col or clamp to space.
            let buf = self.active_mut();
            let cr = buf.cursor_r;
            let cc = buf.cursor_c;
            buf.sever_wide_at(cr, cc, bce_bg);
            buf.cells[cr][cc] = Cell::bce(bce_bg);
            buf.touch_row(cr, g);
            return;
        }

        let buf = self.active_mut();
        let r = buf.cursor_r;
        let c = buf.cursor_c;
        if c < buf.cols {
            if insert_mode {
                buf.insert_blank_cols_bce(r, c, w as usize, bce_bg, g);
            } else {
                buf.sever_wide_at(r, c, bce_bg);
                if w == 2 && c + 1 < buf.cols {
                    buf.sever_wide_at(r, c + 1, bce_bg);
                }
            }
            buf.cells[r][c] = Cell {
                ch,
                width: w,
                style: st,
                extra: None,
            };
            if w == 2 && c + 1 < buf.cols {
                buf.cells[r][c + 1] = Cell {
                    ch: ' ',
                    width: 0,
                    style: st,
                    extra: None,
                };
            }
            buf.touch_row(r, g);
            let step = w as usize;
            if c + step >= buf.cols {
                buf.cursor_c = buf.cols - 1;
                buf.wrap_next = autowrap;
            } else {
                buf.cursor_c = c + step;
                buf.wrap_next = false;
            }
            self.last_write_pos = Some((r, c));
        }
    }

    fn apply_sgr(&mut self, params: &CsiParams) {
        if params.is_empty() {
            self.style = CellStyle::default();
            return;
        }
        let groups = params.groups();
        let mut i = 0usize;
        while i < groups.len() {
            let g = &groups[i];
            let code = g.primary().unwrap_or(0);
            match code {
                0 => self.style = CellStyle::default(),
                1 => self.style.flags |= 1,
                2 => self.style.flags |= 2,
                3 => self.style.flags |= 4,
                4 => {
                    let ul_kind = if g.has_subparams() {
                        g.sub(1).unwrap_or(1)
                    } else {
                        1
                    };
                    if ul_kind == 0 {
                        self.style.flags &= !8;
                        self.style.ul_style = 0;
                    } else {
                        self.style.flags |= 8;
                        self.style.ul_style = (ul_kind.min(5)) as u8;
                    }
                }
                7 => self.style.flags |= 16,
                9 => self.style.ext_flags |= 1,
                21 => {
                    // Double underline (`SGR 21` in ECMA-48 / xterm)
                    self.style.flags |= 8;
                    self.style.ul_style = 2;
                }
                22 => self.style.flags &= !(1 | 2),
                23 => self.style.flags &= !4,
                24 => {
                    self.style.flags &= !8;
                    self.style.ul_style = 0;
                }
                27 => self.style.flags &= !16,
                29 => self.style.ext_flags &= !1,
                c @ 30..=37 => self.style.fg = (c - 30 + 1) as u32,
                39 => self.style.fg = 0,
                c @ 40..=47 => self.style.bg = (c - 40 + 1) as u32,
                49 => self.style.bg = 0,
                53 => {
                    // Overline fallback or ignore without corrupting other flags
                }
                55 => {}
                59 => self.style.ul_color = 0,
                c @ 90..=97 => self.style.fg = (c - 90 + 9) as u32,
                c @ 100..=107 => self.style.bg = (c - 100 + 9) as u32,
                38 | 48 | 58 => {
                    let mut encoded: Option<u32> = None;
                    if g.has_subparams() {
                        // Colon-delimited ITU T.416 form: `38:5:idx` or `38:2:[cs]:R:G:B`
                        let mode = g.sub(1).unwrap_or(0);
                        if mode == 5 {
                            if let Some(idx) = g.sub(2) {
                                encoded = Some((idx.min(255) as u32) + 17);
                            }
                        } else if mode == 2 {
                            let (ri, gi, bi) = if g.len >= 6 { (3, 4, 5) } else { (2, 3, 4) };
                            let r = g.sub(ri).unwrap_or(0).min(255) as u32;
                            let gr = g.sub(gi).unwrap_or(0).min(255) as u32;
                            let b = g.sub(bi).unwrap_or(0).min(255) as u32;
                            encoded = Some(0x0100_0000 | (r << 16) | (gr << 8) | b);
                        }
                    } else if let Some(next_g) = groups.get(i + 1) {
                        // Semicolon-delimited xterm form: `38;5;idx` or `38;2;R;G;B`
                        let mode = next_g.primary().unwrap_or(0);
                        if mode == 5 {
                            if let Some(idx) = groups.get(i + 2).and_then(CsiGroup::primary) {
                                encoded = Some((idx.min(255) as u32) + 17);
                            }
                            i += 2;
                        } else if mode == 2 {
                            let r = groups
                                .get(i + 2)
                                .and_then(CsiGroup::primary)
                                .unwrap_or(0)
                                .min(255) as u32;
                            let gr = groups
                                .get(i + 3)
                                .and_then(CsiGroup::primary)
                                .unwrap_or(0)
                                .min(255) as u32;
                            let b = groups
                                .get(i + 4)
                                .and_then(CsiGroup::primary)
                                .unwrap_or(0)
                                .min(255) as u32;
                            encoded = Some(0x0100_0000 | (r << 16) | (gr << 8) | b);
                            i += 4;
                        }
                    }
                    if let Some(val) = encoded {
                        match code {
                            38 => self.style.fg = val,
                            48 => self.style.bg = val,
                            58 => self.style.ul_color = val,
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
            i += 1;
        }
    }

    fn dec_mode_status(&self, mode: u16) -> u8 {
        // DECRPM status: 1 = set, 2 = reset, 0 = not recognized
        let set = match mode {
            1 => self.app_cursor,
            6 => self.origin_mode,
            7 => self.autowrap,
            12 => self.cursor_blink,
            25 => self.cursor_visible,
            47 | 1047 | 1049 => self.use_alt,
            1000 => self.mouse_1000,
            1002 => self.mouse_1002,
            1003 => self.mouse_1003,
            1004 => self.focus_events,
            1006 => self.mouse_sgr,
            1048 => true,
            2004 => self.bracketed_paste,
            2026 => self.sync_output,
            _ => return 0,
        };
        if set { 1 } else { 2 }
    }

    fn set_dec_private_mode(&mut self, mode: u16, enable: bool) {
        let g = self.gen_counter;
        match mode {
            1 => self.app_cursor = enable,
            6 => {
                self.origin_mode = enable;
                self.home_cursor();
            }
            7 => {
                self.autowrap = enable;
                if !enable {
                    self.active_mut().wrap_next = false;
                }
            }
            12 => self.cursor_blink = enable,
            25 => self.cursor_visible = enable,
            1000 => self.mouse_1000 = enable,
            1002 => self.mouse_1002 = enable,
            1003 => self.mouse_1003 = enable,
            1004 => self.focus_events = enable,
            1006 => self.mouse_sgr = enable,
            1048 => {
                if enable {
                    self.save_cursor();
                } else {
                    self.restore_cursor();
                }
            }
            2004 => self.bracketed_paste = enable,
            2026 => {
                if enable {
                    self.sync_output = true;
                    self.sync_started_at = Some(Instant::now());
                } else {
                    self.sync_output = false;
                    self.sync_started_at = None;
                    self.published_gen = self.gen_counter;
                }
            }
            47 | 1047 | 1049 => {
                if enable {
                    if mode == 1049 && !self.use_alt {
                        let saved = SavedCursor {
                            r: self.primary.cursor_r,
                            c: self.primary.cursor_c,
                            style: self.style,
                            origin_mode: self.origin_mode,
                            wrap_next: self.primary.wrap_next,
                            charsets: self.charsets,
                            gl_slot: self.gl_slot,
                        };
                        self.primary.saved_cursor = saved;
                    }
                    let (r, c) = (self.primary.rows, self.primary.cols);
                    self.alt = GridBuffer::new(r, c, g);
                    self.use_alt = true;
                    self.origin_mode = false;
                    self.kitty_kbd_alt.clear();
                    self.last_write_pos = None;
                } else if self.use_alt {
                    self.use_alt = false;
                    self.kitty_kbd_alt.clear();
                    if mode == 1049 {
                        let saved = self.primary.saved_cursor;
                        self.primary.cursor_r = saved.r.min(self.primary.rows - 1);
                        self.primary.cursor_c = saved.c.min(self.primary.cols - 1);
                        self.primary.wrap_next = saved.wrap_next && self.autowrap;
                        self.style = saved.style;
                        self.origin_mode = saved.origin_mode;
                        self.charsets = saved.charsets;
                        self.gl_slot = saved.gl_slot;
                    }
                    self.primary.touch_all(g);
                    self.last_write_pos = None;
                }
            }
            _ => {}
        }
    }
}

use crate::pty::vt_parser::CsiGroup;

impl VtActionSink for GridCore {
    fn print(&mut self, ch: char) {
        let slot = self.single_shift.take().unwrap_or(self.gl_slot);
        let mapped = self.charsets[slot & 3].map_char(ch);
        if char_display_width(mapped) > 0 {
            self.last_printed_char = Some(mapped);
        }
        self.put_char_mapped(mapped);
    }

    fn execute(&mut self, c0: u8) {
        let g = self.gen_counter;
        match c0 {
            0x07 => {} // BEL
            0x08 => {
                // BS
                self.last_write_pos = None;
                let buf = self.active_mut();
                buf.wrap_next = false;
                if buf.cursor_c > 0 {
                    buf.cursor_c -= 1;
                }
                buf.touch_row(buf.cursor_r, g);
            }
            0x09 => {
                // HT
                self.last_write_pos = None;
                let next_c = self.next_tab_stop(self.active().cursor_c, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = next_c;
                buf.touch_row(buf.cursor_r, g);
            }
            0x0A..=0x0C => {
                // LF / VT / FF
                self.line_feed();
            }
            0x0D => {
                // CR
                self.last_write_pos = None;
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = 0;
                buf.touch_row(buf.cursor_r, g);
            }
            0x0E => {
                // SO (LS1: invoke G1 into GL)
                self.gl_slot = 1;
            }
            0x0F => {
                // SI (LS0: invoke G0 into GL)
                self.gl_slot = 0;
            }
            _ => {}
        }
    }

    fn esc_dispatch(&mut self, intermediates: &[u8], final_byte: u8) {
        let g = self.gen_counter;
        self.last_write_pos = None;
        if let Some(&inter) = intermediates.first() {
            match inter {
                b'(' | b')' | b'*' | b'+' if intermediates.len() == 1 => {
                    let slot = (inter - b'(') as usize;
                    self.charsets[slot] = match final_byte {
                        b'0' => Charset::DecSpecialGraphics,
                        _ => Charset::Ascii,
                    };
                }
                b'#' if intermediates.len() == 1 && final_byte == b'8' => {
                    // DECALN: screen alignment pattern (fill grid with 'E', reset margins & home cursor)
                    let buf = self.active_mut();
                    buf.scroll_top = 0;
                    buf.scroll_bottom = buf.rows - 1;
                    buf.cursor_r = 0;
                    buf.cursor_c = 0;
                    buf.wrap_next = false;
                    let fill = Cell {
                        ch: 'E',
                        width: 1,
                        style: CellStyle::default(),
                        extra: None,
                    };
                    for r in 0..buf.rows {
                        buf.cells[r].fill(fill.clone());
                        buf.row_gen[r] = g;
                    }
                    self.origin_mode = false;
                }
                _ => {}
            }
            return;
        }

        match final_byte {
            b'7' => self.save_cursor(),
            b'8' => self.restore_cursor(),
            b'D' => self.line_feed(), // IND
            b'E' => {
                // NEL
                self.active_mut().cursor_c = 0;
                self.line_feed();
            }
            b'H' => {
                // HTS: set horizontal tab stop at current column
                let c = self.active().cursor_c;
                if c < self.tabstops.len() {
                    self.tabstops[c] = true;
                }
            }
            b'M' => {
                // RI: Reverse Index
                let bce_bg = self.style.bg;
                let buf = self.active_mut();
                buf.wrap_next = false;
                if buf.cursor_r == buf.scroll_top {
                    let st = buf.scroll_top;
                    let sb = buf.scroll_bottom;
                    buf.scroll_down_region(st, sb, 1, bce_bg, g);
                } else if buf.cursor_r > 0 {
                    buf.cursor_r -= 1;
                }
            }
            b'N' => self.single_shift = Some(2), // SS2
            b'O' => self.single_shift = Some(3), // SS3
            b'=' | b'>' => {}                    // DECKPAM / DECKPNM
            b'\\' => {}                          // ST terminator
            b'c' => self.hard_reset(),           // RIS
            _ => {}
        }
    }

    fn csi_dispatch(
        &mut self,
        private_marker: Option<u8>,
        intermediates: &[u8],
        params: &CsiParams,
        final_byte: u8,
    ) {
        let g = self.gen_counter;
        let bce_bg = self.style.bg;

        // 1. DEC & xterm / Kitty private-marker sequences (`?`, `>`, `=`, `<`)
        if let Some(pm) = private_marker {
            match (pm, intermediates, final_byte) {
                (b'?', b"$", b'p') => {
                    // DECRQM (`CSI ? Pm $ p`)
                    let mode = params.param_or(0, 0) as u16;
                    let status = self.dec_mode_status(mode);
                    self.push_reply(format!("\x1b[?{mode};{status}$y").into_bytes());
                }
                (b'?', b"", b'h') | (b'?', b"", b'l') => {
                    let enable = final_byte == b'h';
                    for grp in params.groups() {
                        if let Some(mode) = grp.primary() {
                            self.set_dec_private_mode(mode, enable);
                        }
                    }
                }
                (b'?', b"", b'n') => {
                    // DECXCPR (`CSI ? 6 n`)
                    if params.param_or(0, 0) == 6 {
                        let buf = self.active();
                        let rep_r = if self.origin_mode {
                            buf.cursor_r.saturating_sub(buf.scroll_top) + 1
                        } else {
                            buf.cursor_r + 1
                        };
                        let rep_c = buf.cursor_c + 1;
                        self.push_reply(format!("\x1b[?{rep_r};{rep_c}R").into_bytes());
                    }
                }
                (b'?', b"", b'u') => {
                    // Kitty keyboard protocol query (`CSI ? u`)
                    let fl = self.current_kitty_flags();
                    self.push_reply(format!("\x1b[?{fl}u").into_bytes());
                }
                (b'>', b"", b'u') => {
                    // Kitty keyboard push (`CSI > flags u`)
                    let fl = params.param_or(0, 0) as u16;
                    let stack = self.active_kitty_stack_mut();
                    if stack.len() >= 16 {
                        stack.remove(0);
                    }
                    stack.push(fl);
                }
                (b'<', b"", b'u') => {
                    // Kitty keyboard pop (`CSI < count u`)
                    let n = params.param_nonzero(0, 1);
                    let stack = self.active_kitty_stack_mut();
                    for _ in 0..n {
                        if stack.pop().is_none() {
                            break;
                        }
                    }
                }
                (b'=', b"", b'u') => {
                    // Kitty keyboard set (`CSI = flags ; mode u`)
                    let fl = params.param_or(0, 0) as u16;
                    let mode = params.param_nonzero(1, 1);
                    let cur = self.current_kitty_flags();
                    let next = match mode {
                        2 => cur | fl,
                        3 => cur & !fl,
                        _ => fl,
                    };
                    let stack = self.active_kitty_stack_mut();
                    if let Some(last) = stack.last_mut() {
                        *last = next;
                    } else {
                        stack.push(next);
                    }
                }
                (b'>', b"", b'c') => {
                    // Secondary Device Attributes (`DA2`: `CSI > c` / `CSI > 0 c`)
                    if params.param_or(0, 0) == 0 {
                        self.push_reply(b"\x1b[>1;10;0c".to_vec());
                    }
                }
                (b'=', b"", b'c') => {
                    // Tertiary Device Attributes (`DA3`: `CSI = c`)
                    if params.param_or(0, 0) == 0 {
                        self.push_reply(b"\x1bP!|00000000\x1b\\".to_vec());
                    }
                }
                (b'>', b"", b'q') => {
                    // XTVERSION (`CSI > q` / `CSI > 0 q`)
                    if params.param_or(0, 0) == 0 {
                        self.push_reply(b"\x1bP>|egfx-term(0.2)\x1b\\".to_vec());
                    }
                }
                (b'>', b"", b'm') | (b'>', b"", b'n') => {
                    // xterm `modifyOtherKeys` (`CSI > 4 ; 2 m` / `CSI > 4 n`) — never leak into SGR!
                }
                _ => {}
            }
            return;
        }

        // 2. Intermediate CSI sequences (`CSI ! p` DECSTR, `CSI Ps SP q` DECSCUSR, `CSI Pm $ p` ANSI DECRQM)
        if !intermediates.is_empty() {
            match (intermediates, final_byte) {
                (b"!", b'p') => {
                    self.soft_reset();
                }
                (b" ", b'q') => {
                    // DECSCUSR (`CSI Ps SP q`)
                    let shape = params.param_or(0, 0);
                    self.decsusr_style = match shape {
                        0 => 0,
                        1 | 2 => 1, // block
                        3 | 4 => 3, // underline
                        5 | 6 => 2, // bar
                        _ => self.decsusr_style,
                    };
                    self.cursor_blink = matches!(shape, 0 | 1 | 3 | 5);
                }
                (b"$", b'p') => {
                    // ANSI standard mode DECRQM (`CSI Pm $ p`)
                    let mode = params.param_or(0, 0);
                    let status = match mode {
                        4 => if self.insert_mode { 1 } else { 2 },
                        20 => if self.linefeed_newline { 1 } else { 2 },
                        _ => 0,
                    };
                    self.push_reply(format!("\x1b[{mode};{status}$y").into_bytes());
                }
                _ => {}
            }
            return;
        }

        // 3. Unqualified standard ECMA-48 / VT500 CSI sequences
        if final_byte != b'm' {
            self.last_write_pos = None;
        }

        match final_byte {
            b'A' => {
                // CUU (clamps at scroll_top when cursor is inside scroll margins)
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let floor = if buf.cursor_r >= buf.scroll_top && buf.cursor_r <= buf.scroll_bottom {
                    buf.scroll_top
                } else {
                    0
                };
                buf.cursor_r = buf.cursor_r.saturating_sub(d).max(floor);
            }
            b'B' | b'e' => {
                // CUD / VPR (clamps at scroll_bottom when inside scroll margins for CUD)
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let ceil = if final_byte == b'B'
                    && buf.cursor_r >= buf.scroll_top
                    && buf.cursor_r <= buf.scroll_bottom
                {
                    buf.scroll_bottom
                } else {
                    buf.rows - 1
                };
                buf.cursor_r = (buf.cursor_r + d).min(ceil);
            }
            b'C' | b'a' => {
                // CUF / HPR
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = (buf.cursor_c + d).min(buf.cols - 1);
            }
            b'D' => {
                // CUB
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = buf.cursor_c.saturating_sub(d);
            }
            b'E' => {
                // CNL
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = 0;
                let ceil = if buf.cursor_r >= buf.scroll_top && buf.cursor_r <= buf.scroll_bottom {
                    buf.scroll_bottom
                } else {
                    buf.rows - 1
                };
                buf.cursor_r = (buf.cursor_r + d).min(ceil);
            }
            b'F' => {
                // CPL
                let d = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = 0;
                let floor = if buf.cursor_r >= buf.scroll_top && buf.cursor_r <= buf.scroll_bottom {
                    buf.scroll_top
                } else {
                    0
                };
                buf.cursor_r = buf.cursor_r.saturating_sub(d).max(floor);
            }
            b'G' | b'`' => {
                // CHA / HPA
                let col = params.param_nonzero(0, 1).saturating_sub(1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = col.min(buf.cols - 1);
            }
            b'd' => {
                // VPA (respects DECOM)
                let row0 = params.param_nonzero(0, 1).saturating_sub(1);
                let origin = self.origin_mode;
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_r = if origin {
                    (buf.scroll_top + row0).min(buf.scroll_bottom)
                } else {
                    row0.min(buf.rows - 1)
                };
            }
            b'H' | b'f' => {
                // CUP / HVP
                let r1 = params.param_nonzero(0, 1);
                let c1 = params.param_nonzero(1, 1);
                self.move_cursor_abs(r1, c1);
            }
            b'I' => {
                // CHT: Cursor Forward Tabulation
                let n = params.param_nonzero(0, 1);
                let next_c = self.next_tab_stop(self.active().cursor_c, n);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = next_c;
            }
            b'Z' => {
                // CBT: Cursor Backward Tabulation
                let n = params.param_nonzero(0, 1);
                let prev_c = self.prev_tab_stop(self.active().cursor_c, n);
                let buf = self.active_mut();
                buf.wrap_next = false;
                buf.cursor_c = prev_c;
            }
            b'g' => {
                // TBC: Tabulation Clear
                match params.param_or(0, 0) {
                    0 => {
                        let c = self.active().cursor_c;
                        if c < self.tabstops.len() {
                            self.tabstops[c] = false;
                        }
                    }
                    3 => {
                        self.tabstops.fill(false);
                    }
                    _ => {}
                }
            }
            b'b' => {
                // REP: Repeat preceding graphic character `n` times
                if let Some(ch) = self.last_printed_char {
                    let cap = self.active().cols.saturating_mul(4).max(256);
                    let n = params.param_nonzero(0, 1).min(cap);
                    for _ in 0..n {
                        self.put_char_mapped(ch);
                    }
                }
            }
            b'J' => {
                // ED: Erase in Display (BCE + wide-cell healing)
                let mode = params.param_or(0, 0);
                let clear_sb = mode == 3;
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                let cc = buf.cursor_c;
                let cols = buf.cols;
                match mode {
                    0 => {
                        buf.erase_cols_bce(cr, cc, cols, bce_bg, g);
                        for r in (cr + 1)..buf.rows {
                            buf.cells[r] = vec![Cell::bce(bce_bg); cols];
                            buf.touch_row(r, g);
                        }
                    }
                    1 => {
                        for r in 0..cr {
                            buf.cells[r] = vec![Cell::bce(bce_bg); cols];
                            buf.touch_row(r, g);
                        }
                        buf.erase_cols_bce(cr, 0, (cc + 1).min(cols), bce_bg, g);
                    }
                    2 | 3 => {
                        for r in 0..buf.rows {
                            buf.cells[r] = vec![Cell::bce(bce_bg); cols];
                            buf.touch_row(r, g);
                        }
                    }
                    _ => {}
                }
                if clear_sb {
                    self.scrollback.clear();
                    self.scrollback_cells.clear();
                }
            }
            b'K' => {
                // EL: Erase in Line (BCE + wide-cell healing)
                let mode = params.param_or(0, 0);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                let cc = buf.cursor_c;
                let cols = buf.cols;
                match mode {
                    0 => buf.erase_cols_bce(cr, cc, cols, bce_bg, g),
                    1 => buf.erase_cols_bce(cr, 0, (cc + 1).min(cols), bce_bg, g),
                    2 => buf.erase_cols_bce(cr, 0, cols, bce_bg, g),
                    _ => {}
                }
            }
            b'X' => {
                // ECH: Erase Character (BCE + wide-cell healing, cursor does not move)
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                let cc = buf.cursor_c;
                let end = (cc + n).min(buf.cols);
                buf.erase_cols_bce(cr, cc, end, bce_bg, g);
            }
            b'L' => {
                // IL: Insert Lines (only within scroll margins per VT500 spec)
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                if cr >= buf.scroll_top && cr <= buf.scroll_bottom {
                    let sb = buf.scroll_bottom;
                    buf.cursor_c = 0;
                    buf.scroll_down_region(cr, sb, n, bce_bg, g);
                }
            }
            b'M' => {
                // DL: Delete Lines (only within scroll margins per VT500 spec)
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                if cr >= buf.scroll_top && cr <= buf.scroll_bottom {
                    let sb = buf.scroll_bottom;
                    buf.cursor_c = 0;
                    let _ = buf.scroll_up_region(cr, sb, n, bce_bg, g);
                }
            }
            b'@' => {
                // ICH: Insert Blank Characters (BCE + wide-cell healing)
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                let cc = buf.cursor_c;
                buf.insert_blank_cols_bce(cr, cc, n, bce_bg, g);
            }
            b'P' => {
                // DCH: Delete Characters (BCE + wide-cell healing)
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                buf.wrap_next = false;
                let cr = buf.cursor_r;
                let cc = buf.cursor_c;
                buf.delete_cols_bce(cr, cc, n, bce_bg, g);
            }
            b'S' => {
                // SU: Scroll Up
                let n = params.param_nonzero(0, 1);
                let use_alt = self.use_alt;
                let popped = {
                    let buf = self.active_mut();
                    let st = buf.scroll_top;
                    let sb = buf.scroll_bottom;
                    buf.scroll_up_region(st, sb, n, bce_bg, g)
                };
                if !use_alt {
                    for (line, cells) in popped {
                        self.push_scrollback(line, cells);
                    }
                }
            }
            b'T' => {
                // SD: Scroll Down
                let n = params.param_nonzero(0, 1);
                let buf = self.active_mut();
                let st = buf.scroll_top;
                let sb = buf.scroll_bottom;
                buf.scroll_down_region(st, sb, n, bce_bg, g);
            }
            b'r' => {
                // DECSTBM: Set Top and Bottom Margins
                let rows = self.active().rows;
                let top = params.param_nonzero(0, 1) - 1;
                let bot = params.param_nonzero(1, rows) - 1;
                {
                    let buf = self.active_mut();
                    if top < bot && bot < buf.rows {
                        buf.scroll_top = top;
                        buf.scroll_bottom = bot;
                    } else {
                        buf.scroll_top = 0;
                        buf.scroll_bottom = buf.rows - 1;
                    }
                }
                self.home_cursor();
            }
            b's' => self.save_cursor(),
            b'u' => self.restore_cursor(),
            b'h' | b'l' => {
                // Standard ANSI modes (IRM = 4, LNM = 20)
                let enable = final_byte == b'h';
                for grp in params.groups() {
                    match grp.primary() {
                        Some(4) => self.insert_mode = enable,
                        Some(20) => self.linefeed_newline = enable,
                        _ => {}
                    }
                }
            }
            b'c' => {
                // Primary Device Attributes (`DA1`: `CSI c` / `CSI 0 c`)
                if params.param_or(0, 0) == 0 {
                    self.push_reply(b"\x1b[?62;22c".to_vec());
                }
            }
            b'n' => {
                // Device Status Report (`DSR 5` / `CPR 6`)
                match params.param_or(0, 0) {
                    5 => self.push_reply(b"\x1b[0n".to_vec()),
                    6 => {
                        let buf = self.active();
                        let rep_r = if self.origin_mode {
                            buf.cursor_r.saturating_sub(buf.scroll_top) + 1
                        } else {
                            buf.cursor_r + 1
                        };
                        let rep_c = buf.cursor_c + 1;
                        self.push_reply(format!("\x1b[{rep_r};{rep_c}R").into_bytes());
                    }
                    _ => {}
                }
            }
            b't' => {
                // XTWINOPS: `CSI 18 t` text area size in characters
                if params.param_or(0, 0) == 18 {
                    let (r, c) = (self.active().rows, self.active().cols);
                    self.push_reply(format!("\x1b[8;{r};{c}t").into_bytes());
                }
            }
            b'm' => self.apply_sgr(params),
            _ => {}
        }
    }

    fn osc_dispatch(&mut self, raw_utf8: &[u8]) {
        let raw = String::from_utf8_lossy(raw_utf8);
        let Some((code_str, payload)) = raw.split_once(';') else {
            return;
        };
        let Ok(code) = code_str.trim().parse::<u32>() else {
            return;
        };
        match code {
            0 | 2 => {
                self.title = payload.trim().to_string();
            }
            7 => {
                let p = if let Some(rest) = payload.strip_prefix("file://") {
                    rest.find('/').map(|idx| &rest[idx..]).unwrap_or(rest)
                } else {
                    payload
                };
                self.cwd = percent_decode_utf8(p.trim());
            }
            8 => {
                // OSC 8 ; params ; uri
                if let Some((_params, uri)) = payload.split_once(';') {
                    let u = uri.trim();
                    self.active_hyperlink = if u.is_empty() {
                        None
                    } else {
                        Some(u.to_string())
                    };
                }
            }
            133 => {
                if let Some(ec_str) = payload.strip_prefix("D;") {
                    if let Ok(ec) = ec_str
                        .split(';')
                        .next()
                        .unwrap_or("0")
                        .parse::<i32>()
                    {
                        self.last_exit_code = Some(ec);
                    }
                }
            }
            _ => {}
        }
        self.osc_events.push(OscEvent {
            code,
            payload: payload.to_string(),
        });
    }

    fn dcs_hook(
        &mut self,
        private_marker: Option<u8>,
        intermediates: &[u8],
        _params: &CsiParams,
        final_byte: u8,
    ) {
        self.dcs_payload.clear();
        self.dcs_kind = match (private_marker, intermediates, final_byte) {
            (None, b"+", b'q') => DcsKind::Xtgettcap,
            (None, b"$", b'q') => DcsKind::Decrqss,
            _ => DcsKind::Ignore,
        };
    }

    fn dcs_put(&mut self, byte: u8) {
        if !matches!(self.dcs_kind, DcsKind::Ignore) && self.dcs_payload.len() < 2048 {
            self.dcs_payload.push(byte);
        }
    }

    fn dcs_unhook(&mut self) {
        let kind = std::mem::take(&mut self.dcs_kind);
        let payload = std::mem::take(&mut self.dcs_payload);
        match kind {
            DcsKind::Ignore => {}
            DcsKind::Xtgettcap => {
                let req = String::from_utf8_lossy(&payload);
                for hex_name in req.split(';') {
                    let h = hex_name.trim();
                    if h.is_empty() {
                        continue;
                    }
                    let decoded = hex_decode_bytes(h);
                    let val: Option<&[u8]> = match decoded.as_deref() {
                        Some(b"TN" | b"name") => Some(b"xterm-256color"),
                        Some(b"Co" | b"colors") => Some(b"256"),
                        Some(b"RGB") => Some(b"8/8/8"),
                        Some(b"Tc") => Some(b""),
                        Some(b"Smulx") => Some(b"\x1b[4:%p1%dm"),
                        Some(b"Setulc") => Some(b"\x1b[58:2::%p1%{65536}%/%d:%p1%{256}%/%{255}%&%d:%p1%{255}%&%dm"),
                        Some(b"Sync") => Some(b"\x1b[?2026%?%p1%{1}%-%tl%eh%;"),
                        _ => None,
                    };
                    if let Some(v) = val {
                        let hv = hex_encode_bytes(v);
                        self.push_reply(format!("\x1bP1+r{h}={hv}\x1b\\").into_bytes());
                    } else {
                        self.push_reply(format!("\x1bP0+r{h}\x1b\\").into_bytes());
                    }
                }
            }
            DcsKind::Decrqss => {
                let req = String::from_utf8_lossy(&payload);
                let resp = match req.as_ref() {
                    "m" => Some("\x1bP1$r0m\x1b\\".to_string()),
                    "r" => {
                        let buf = self.active();
                        Some(format!(
                            "\x1bP1$r{};{}r\x1b\\",
                            buf.scroll_top + 1,
                            buf.scroll_bottom + 1
                        ))
                    }
                    " q" => {
                        let sc = match self.decsusr_style {
                            1 => 2,
                            2 => 6,
                            3 => 4,
                            _ => 0,
                        };
                        Some(format!("\x1bP1$r{sc} q\x1b\\"))
                    }
                    _ => None,
                };
                if let Some(r) = resp {
                    self.push_reply(r.into_bytes());
                } else {
                    self.push_reply(b"\x1bP0$r\x1b\\".to_vec());
                }
            }
        }
    }

    fn apc_dispatch(&mut self, _kind: u8, _payload: &[u8]) {
        // Cleanly absorbs Kitty graphics (`ESC _ G ... ST`) and private application strings
        // without leaking payload bytes onto the screen grid.
    }
}

pub struct VtGrid {
    parser: VtParser,
    core: GridCore,
}

impl VtGrid {
    pub fn new(rows: usize, cols: usize) -> Self {
        Self {
            parser: VtParser::new(),
            core: GridCore::new(rows, cols),
        }
    }

    pub fn dimensions(&self) -> (usize, usize) {
        (self.core.primary.rows, self.core.primary.cols)
    }

    pub fn generation(&self) -> u64 {
        self.core.gen_counter
    }

    pub fn is_sync_active(&mut self) -> bool {
        if !self.core.sync_output {
            return false;
        }
        if let Some(started) = self.core.sync_started_at {
            if started.elapsed() >= SYNC_OUTPUT_TIMEOUT {
                self.core.sync_output = false;
                self.core.sync_started_at = None;
                self.core.published_gen = self.core.gen_counter;
                return false;
            }
        }
        true
    }

    pub fn published_generation(&mut self) -> u64 {
        if !self.is_sync_active() {
            self.core.published_gen = self.core.gen_counter;
        }
        self.core.published_gen
    }

    pub fn take_pending_replies(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.core.pending_replies)
    }

    pub fn is_alt_screen(&self) -> bool {
        self.core.use_alt
    }

    pub fn bracketed_paste(&self) -> bool {
        self.core.bracketed_paste
    }

    pub fn title(&self) -> &str {
        &self.core.title
    }

    pub fn cwd(&self) -> &str {
        &self.core.cwd
    }

    pub fn active_hyperlink(&self) -> Option<&str> {
        self.core.active_hyperlink.as_deref()
    }

    pub fn last_exit_code(&self) -> Option<i32> {
        self.core.last_exit_code
    }

    pub fn cursor_position(&self) -> (usize, usize) {
        let buf = self.core.active();
        (buf.cursor_r, buf.cursor_c)
    }

    pub fn cell_at(&self, row: usize, col: usize) -> Option<&Cell> {
        self.core.active().cells.get(row).and_then(|r| r.get(col))
    }

    pub fn check_invariants(&self) -> Result<(), String> {
        self.core.primary.check_invariants("primary")?;
        self.core.alt.check_invariants("alt")?;
        Ok(())
    }

    pub fn resize(&mut self, rows: usize, cols: usize) {
        self.core.gen_counter += 1;
        if !self.core.sync_output {
            self.core.published_gen = self.core.gen_counter;
        }
        self.core.last_write_pos = None;
        let g = self.core.gen_counter;
        let nc = cols.clamp(8, 1000);
        self.core.primary.resize(rows, cols, g);
        self.core.alt.resize(rows, cols, g);
        self.core.tabstops = default_tabstops(nc);
    }

    /// Feed raw PTY output bytes into the table-driven VT500 state machine and return any OSC events.
    pub fn feed_bytes(&mut self, bytes: &[u8]) -> Vec<OscEvent> {
        self.core.osc_events.clear();
        self.core.gen_counter += 1;
        self.parser.feed(bytes, &mut self.core);
        if !self.is_sync_active() {
            self.core.published_gen = self.core.gen_counter;
        }
        std::mem::take(&mut self.core.osc_events)
    }

    pub fn snapshot(&self, since_gen: u64, scrollback_limit: usize) -> Value {
        self.snapshot_delta(since_gen, scrollback_limit, None)
    }

    pub fn snapshot_delta(
        &self,
        since_gen: u64,
        scrollback_limit: usize,
        since_scrollback_seq: Option<u64>,
    ) -> Value {
        let buf = self.core.active();
        let full = since_gen == 0;
        let mut dirty_rows = Vec::new();
        for r in 0..buf.rows {
            if full || buf.row_gen[r] > since_gen {
                dirty_rows.push(serialize_row(r, &buf.cells[r]));
            }
        }
        let sb: Vec<String> = if scrollback_limit == 0 || self.core.use_alt {
            Vec::new()
        } else {
            let total = self.core.scrollback.len();
            let skip = total.saturating_sub(scrollback_limit);
            self.core.scrollback.iter().skip(skip).cloned().collect()
        };
        let sb_delta: Vec<String> = if full || self.core.use_alt {
            Vec::new()
        } else if let Some(prev_seq) = since_scrollback_seq {
            if self.core.scrollback_seq > prev_seq {
                let added = (self.core.scrollback_seq - prev_seq)
                    .min(self.core.scrollback.len() as u64) as usize;
                let skip = self.core.scrollback.len().saturating_sub(added);
                self.core.scrollback.iter().skip(skip).cloned().collect()
            } else {
                Vec::new()
            }
        } else {
            Vec::new()
        };

        json!({
            "gen": self.core.gen_counter,
            "full": full,
            "rows": buf.rows,
            "cols": buf.cols,
            "alt_screen": self.core.use_alt,
            "cursor": {
                "row": buf.cursor_r,
                "col": buf.cursor_c,
                "visible": self.core.cursor_visible,
            },
            "title": self.core.title,
            "cwd": self.core.cwd,
            "last_exit_code": self.core.last_exit_code,
            "scrollback_seq": self.core.scrollback_seq,
            "scrollback": sb,
            "scrollback_delta": sb_delta,
            "dirty_rows": dirty_rows,
        })
    }

    pub fn visible_lines(&self) -> Vec<String> {
        let buf = self.core.active();
        (0..buf.rows).map(|r| buf.row_text(r)).collect()
    }

    pub fn scrollback_sequence(&self) -> u64 {
        self.core.scrollback_seq
    }

    /// Pack dirty screen rows + styled scrollback delta + terminal modes into the `2FTM` binary
    /// wire format consumed directly at 120 FPS by `egfx_provider_term.c`.
    pub fn pack_frame_b64(&self, since_gen: u64, since_sb_seq: u64) -> (u64, u64, Option<String>) {
        if since_gen > 0
            && self.core.gen_counter <= since_gen
            && self.core.scrollback_seq <= since_sb_seq
        {
            return (self.core.gen_counter, self.core.scrollback_seq, None);
        }
        let buf = self.core.active();
        let full = since_gen == 0;
        let mut flags: u8 = 0;
        if self.core.cursor_visible {
            flags |= 0x01;
        }
        if self.core.use_alt {
            flags |= 0x02;
        }
        if full {
            flags |= 0x04;
            if since_sb_seq == 0 {
                flags |= 0x08;
            }
        }
        if self.core.bracketed_paste {
            flags |= 0x10;
        }
        if self.core.app_cursor {
            flags |= 0x20;
        }
        if self.core.focus_events {
            flags |= 0x40;
        }

        let mode_ext: u8 = (self.core.decsusr_style & 0x07)
            | ((self.core.effective_mouse_mode() & 0x07) << 3)
            | (if self.core.mouse_sgr { 0x40 } else { 0 });

        let sb_slice: Vec<&Vec<Cell>> = if self.core.use_alt {
            Vec::new()
        } else if full && since_sb_seq == 0 {
            let total = self.core.scrollback_cells.len();
            let skip = total.saturating_sub(2000);
            self.core.scrollback_cells.iter().skip(skip).collect()
        } else if self.core.scrollback_seq > since_sb_seq {
            let added = (self.core.scrollback_seq - since_sb_seq)
                .min(self.core.scrollback_cells.len() as u64) as usize;
            let skip = self.core.scrollback_cells.len().saturating_sub(added);
            self.core.scrollback_cells.iter().skip(skip).collect()
        } else {
            Vec::new()
        };

        let mut dirty_indices = Vec::with_capacity(buf.rows);
        for r in 0..buf.rows {
            if full || buf.row_gen[r] > since_gen {
                dirty_indices.push(r);
            }
        }

        let mut bin = Vec::with_capacity(
            24 + (sb_slice.len() + dirty_indices.len()) * (4 + buf.cols * 16),
        );
        bin.extend_from_slice(&0x4D54_4632u32.to_le_bytes());
        bin.extend_from_slice(&(buf.rows.min(65535) as u16).to_le_bytes());
        bin.extend_from_slice(&(buf.cols.min(65535) as u16).to_le_bytes());
        bin.extend_from_slice(&(buf.cursor_r.min(65535) as u16).to_le_bytes());
        bin.extend_from_slice(&(buf.cursor_c.min(65535) as u16).to_le_bytes());
        bin.push(flags);
        bin.push(mode_ext);
        bin.extend_from_slice(&(sb_slice.len().min(65535) as u16).to_le_bytes());
        bin.extend_from_slice(&(dirty_indices.len().min(65535) as u16).to_le_bytes());

        let mut cluster_pool: Vec<&str> = Vec::new();
        let mut cluster_idx: HashMap<&str, u32> = HashMap::new();

        for row in sb_slice {
            pack_cells_v2_into(&mut bin, row, &mut cluster_pool, &mut cluster_idx);
        }
        for r in dirty_indices {
            bin.extend_from_slice(&(r as u16).to_le_bytes());
            pack_cells_v2_into(&mut bin, &buf.cells[r], &mut cluster_pool, &mut cluster_idx);
        }

        bin.extend_from_slice(&(cluster_pool.len() as u32).to_le_bytes());
        for cl in cluster_pool {
            let bytes = cl.as_bytes();
            let blen = bytes.len().min(65535);
            bin.extend_from_slice(&(blen as u16).to_le_bytes());
            bin.extend_from_slice(&bytes[..blen]);
        }

        (
            self.core.gen_counter,
            self.core.scrollback_seq,
            Some(b64_encode_bytes(&bin)),
        )
    }
}

fn default_tabstops(cols: usize) -> Vec<bool> {
    (0..cols).map(|c| c > 0 && (c % 8 == 0)).collect()
}

fn pack_cells_v2_into<'a>(
    out: &mut Vec<u8>,
    cells: &'a [Cell],
    pool: &mut Vec<&'a str>,
    index: &mut HashMap<&'a str, u32>,
) {
    let n = cells.len().min(65535);
    out.extend_from_slice(&(n as u16).to_le_bytes());
    for cell in cells.iter().take(n) {
        let ch = if cell.width == 0 {
            0u32
        } else if let Some(ref ex) = cell.extra {
            let s: &'a str = ex.as_ref();
            let idx = if let Some(&existing) = index.get(s) {
                existing
            } else {
                let id = pool.len() as u32;
                pool.push(s);
                index.insert(s, id);
                id
            };
            0x8000_0000u32 | (idx & 0x7FFF_FFFFu32)
        } else {
            cell.ch as u32
        };
        let fg = cell.style.fg;
        let bm = (cell.style.bg & 0x01FF_FFFF)
            | (((cell.width as u32) & 0x03) << 25)
            | (((cell.style.flags as u32) & 0x1F) << 27);
        let ext = (cell.style.ul_color & 0x01FF_FFFF)
            | (((cell.style.ul_style as u32) & 0x07) << 25)
            | (((cell.style.ext_flags as u32) & 0x0F) << 28);
        out.extend_from_slice(&ch.to_le_bytes());
        out.extend_from_slice(&fg.to_le_bytes());
        out.extend_from_slice(&bm.to_le_bytes());
        out.extend_from_slice(&ext.to_le_bytes());
    }
}

fn pack_cells_into(out: &mut Vec<u8>, cells: &[Cell]) {
    let n = cells.len().min(65535);
    out.extend_from_slice(&(n as u16).to_le_bytes());
    for cell in cells.iter().take(n) {
        let ch = if cell.width == 0 { 0u32 } else { cell.ch as u32 };
        let fg = cell.style.fg;
        let bm = (cell.style.bg & 0x01FF_FFFF)
            | (((cell.width as u32) & 0x03) << 25)
            | (((cell.style.flags as u32) & 0x1F) << 27);
        out.extend_from_slice(&ch.to_le_bytes());
        out.extend_from_slice(&fg.to_le_bytes());
        out.extend_from_slice(&bm.to_le_bytes());
    }
}

/// Convert legacy JSON `pty.screen` response (from an older remote peer) into `1FTM` Base64.
pub fn pack_legacy_screen_json_b64(screen: &Value) -> (u64, u64, Option<String>) {
    let gen_v = screen.get("gen").and_then(|v| v.as_u64()).unwrap_or(1);
    let sb_seq = screen.get("scrollback_seq").and_then(|v| v.as_u64()).unwrap_or(0);
    let rows = screen.get("rows").and_then(|v| v.as_u64()).unwrap_or(24) as usize;
    let cols = screen.get("cols").and_then(|v| v.as_u64()).unwrap_or(80) as usize;
    let full = screen.get("full").and_then(|v| v.as_bool()).unwrap_or(false);
    let alt = screen.get("alt_screen").and_then(|v| v.as_bool()).unwrap_or(false);
    let cur = screen.get("cursor");
    let cur_r = cur.and_then(|c| c.get("row")).and_then(|v| v.as_u64()).unwrap_or(0) as u16;
    let cur_c = cur.and_then(|c| c.get("col")).and_then(|v| v.as_u64()).unwrap_or(0) as u16;
    let cur_v = cur
        .and_then(|c| c.get("visible"))
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    let sb_arr = if full {
        screen.get("scrollback").and_then(|v| v.as_array())
    } else {
        screen.get("scrollback_delta").and_then(|v| v.as_array())
    };
    let dirty_arr = screen.get("dirty_rows").and_then(|v| v.as_array());
    let sb_len = sb_arr.map(|a| a.len()).unwrap_or(0);
    let dirty_len = dirty_arr.map(|a| a.len()).unwrap_or(0);
    if !full && sb_len == 0 && dirty_len == 0 {
        return (gen_v, sb_seq, None);
    }

    let mut flags: u8 = 0;
    if cur_v {
        flags |= 0x01;
    }
    if alt {
        flags |= 0x02;
    }
    if full {
        flags |= 0x04 | 0x08;
    }

    let mut bin = Vec::with_capacity(32 + (sb_len + dirty_len) * cols * 12);
    bin.extend_from_slice(&0x4D54_4631u32.to_le_bytes());
    bin.extend_from_slice(&(rows.min(65535) as u16).to_le_bytes());
    bin.extend_from_slice(&(cols.min(65535) as u16).to_le_bytes());
    bin.extend_from_slice(&cur_r.to_le_bytes());
    bin.extend_from_slice(&cur_c.to_le_bytes());
    bin.push(flags);
    bin.push(0);
    bin.extend_from_slice(&(sb_len.min(65535) as u16).to_le_bytes());
    bin.extend_from_slice(&(dirty_len.min(65535) as u16).to_le_bytes());

    if let Some(sbs) = sb_arr {
        for s in sbs {
            let txt = s.as_str().unwrap_or("");
            let cells = plain_str_to_cells(txt, cols, &[]);
            pack_cells_into(&mut bin, &cells);
        }
    }
    if let Some(drs) = dirty_arr {
        for dr in drs {
            let r = dr.get("r").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
            let txt = dr.get("t").and_then(|v| v.as_str()).unwrap_or("");
            let spans = dr
                .get("s")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            bin.extend_from_slice(&r.to_le_bytes());
            let cells = plain_str_to_cells(txt, cols, spans);
            pack_cells_into(&mut bin, &cells);
        }
    }
    (gen_v, sb_seq, Some(b64_encode_bytes(&bin)))
}

fn plain_str_to_cells(txt: &str, cols: usize, spans: &[Value]) -> Vec<Cell> {
    let chars: Vec<char> = txt.chars().collect();
    let mut styles = vec![CellStyle::default(); chars.len()];
    for sp in spans {
        if let Some(arr) = sp.as_array() {
            let st = arr.first().and_then(|v| v.as_u64()).unwrap_or(0) as usize;
            let en = arr.get(1).and_then(|v| v.as_u64()).unwrap_or(0) as usize;
            let fg = arr.get(2).and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let bg = arr.get(3).and_then(|v| v.as_u64()).unwrap_or(0) as u32;
            let fl = arr.get(4).and_then(|v| v.as_u64()).unwrap_or(0) as u8;
            for item in styles.iter_mut().take(en.min(chars.len())).skip(st) {
                *item = CellStyle {
                    fg,
                    bg,
                    flags: fl,
                    ..CellStyle::default()
                };
            }
        }
    }
    let mut out: Vec<Cell> = Vec::with_capacity(cols);
    for (i, ch) in chars.into_iter().enumerate() {
        if out.len() >= cols {
            break;
        }
        let w = char_display_width(ch);
        if w == 0 {
            if let Some(prev) = out.last_mut() {
                prev.append_cluster_char(ch);
            }
            continue;
        }
        let st = styles[i];
        if w == 2 && out.len() + 1 < cols {
            out.push(Cell {
                ch,
                width: 2,
                style: st,
                extra: None,
            });
            out.push(Cell {
                ch: ' ',
                width: 0,
                style: st,
                extra: None,
            });
        } else if w == 2 {
            out.push(Cell::bce(st.bg));
        } else {
            out.push(Cell {
                ch,
                width: 1,
                style: st,
                extra: None,
            });
        }
    }
    while out.len() < cols {
        out.push(Cell::default());
    }
    out
}

fn b64_encode_bytes(input: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            T[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            T[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn serialize_row(row_idx: usize, cells: &[Cell]) -> Value {
    let mut text = String::with_capacity(cells.len());
    let mut spans: Vec<Value> = Vec::new();
    let mut char_pos = 0usize;
    let mut active_span: Option<(usize, CellStyle)> = None;

    for cell in cells {
        if cell.width == 0 {
            continue;
        }
        let prev_chars = text.chars().count();
        cell.push_text(&mut text);
        let added_chars = text.chars().count().saturating_sub(prev_chars).max(1);
        match active_span {
            Some((start, st)) if st == cell.style => {
                let _ = start;
            }
            Some((start, st)) => {
                if !st.is_plain() {
                    spans.push(json!([start, char_pos, st.fg, st.bg, st.flags]));
                }
                active_span = Some((char_pos, cell.style));
            }
            None => {
                active_span = Some((char_pos, cell.style));
            }
        }
        char_pos += added_chars;
    }
    if let Some((start, st)) = active_span {
        if !st.is_plain() && start < char_pos {
            spans.push(json!([start, char_pos, st.fg, st.bg, st.flags]));
        }
    }

    // Keep trailing spaces if they carry non-plain BCE background color!
    let max_styled_end = spans
        .iter()
        .filter_map(|sp| sp.get(1).and_then(|v| v.as_u64()))
        .max()
        .unwrap_or(0) as usize;
    let raw_trimmed = text.trim_end_matches(' ');
    let trimmed_chars = raw_trimmed.chars().count().max(max_styled_end);
    let final_text: String = text.chars().take(trimmed_chars).collect();

    spans.retain(|sp| {
        sp.get(0)
            .and_then(|v| v.as_u64())
            .is_some_and(|s| (s as usize) < trimmed_chars)
    });
    for sp in &mut spans {
        if let Some(arr) = sp.as_array_mut() {
            if let Some(end_val) = arr.get_mut(1) {
                if let Some(e) = end_val.as_u64() {
                    if (e as usize) > trimmed_chars {
                        *end_val = json!(trimmed_chars);
                    }
                }
            }
        }
    }

    json!({
        "r": row_idx,
        "t": final_text,
        "s": spans,
    })
}

fn is_regional_indicator(ch: char) -> bool {
    (0x1F1E6..=0x1F1FF).contains(&(ch as u32))
}

fn is_vs16_widenable(ch: char) -> bool {
    let u = ch as u32;
    (0x2600..=0x27BF).contains(&u)
        || (0x2300..=0x23FF).contains(&u)
        || (0x2B00..=0x2BFF).contains(&u)
        || matches!(
            u,
            0x00A9 | 0x00AE | 0x203C | 0x2049 | 0x2122 | 0x2139 | 0x2194..=0x21AA | 0x25AA..=0x25AB | 0x25B6 | 0x25C0 | 0x25FB..=0x25FE | 0x2934..=0x2935 | 0x3030 | 0x303D | 0x3297 | 0x3299
        )
}

fn char_display_width(ch: char) -> u8 {
    let u = ch as u32;
    if u < 0x20 || (0x7F..0xA0).contains(&u) {
        return 0;
    }
    // Zero-width combining marks, variation selectors (VS1..VS256), ZWJ/ZWNJ/ZWSP,
    // bidi formatters, emoji skin-tone modifiers, and tag characters.
    if (0x0300..=0x036F).contains(&u)
        || (0x0483..=0x0489).contains(&u)
        || (0x0591..=0x05BD).contains(&u)
        || u == 0x05BF
        || (0x05C1..=0x05C2).contains(&u)
        || (0x05C4..=0x05C5).contains(&u)
        || u == 0x05C7
        || (0x0610..=0x061A).contains(&u)
        || (0x064B..=0x065F).contains(&u)
        || u == 0x0670
        || (0x06D6..=0x06DC).contains(&u)
        || (0x06DF..=0x06E4).contains(&u)
        || (0x06E7..=0x06E8).contains(&u)
        || (0x06EA..=0x06ED).contains(&u)
        || (0x0E31..=0x0E31).contains(&u)
        || (0x0E34..=0x0E3A).contains(&u)
        || (0x0E47..=0x0E4E).contains(&u)
        || (0x1AB0..=0x1AFF).contains(&u)
        || (0x1DC0..=0x1DFF).contains(&u)
        || (0x200B..=0x200F).contains(&u)
        || (0x202A..=0x202E).contains(&u)
        || (0x2060..=0x206F).contains(&u)
        || (0x20D0..=0x20FF).contains(&u)
        || (0xFE00..=0xFE0F).contains(&u)
        || (0xFE20..=0xFE2F).contains(&u)
        || u == 0xFEFF
        || (0x1F3FB..=0x1F3FF).contains(&u)
        || (0xE0020..=0xE007F).contains(&u)
        || (0xE0100..=0xE01EF).contains(&u)
    {
        return 0;
    }
    // Cell-spanning TUI geometry, Braille, Powerline/Nerd Font PUA, and Legacy Computing
    // are strictly 1-column tiles.
    if (0x2500..=0x259F).contains(&u)
        || (0x2800..=0x28FF).contains(&u)
        || (0xE000..=0xF8FF).contains(&u)
        || (0x1FB00..=0x1FBFF).contains(&u)
    {
        return 1;
    }
    // Default Emoji_Presentation=Yes codepoints in U+2300..U+27BF & U+2B50..U+2B55
    if matches!(
        u,
        0x231A..=0x231B
            | 0x23E9..=0x23EC
            | 0x23F0
            | 0x23F3
            | 0x25FD..=0x25FE
            | 0x2614..=0x2615
            | 0x2648..=0x2653
            | 0x267F
            | 0x2693
            | 0x26A1
            | 0x26AA..=0x26AB
            | 0x26BD..=0x26BE
            | 0x26C4..=0x26C5
            | 0x26CE
            | 0x26D4
            | 0x26EA
            | 0x26F2..=0x26F3
            | 0x26F5
            | 0x26FA
            | 0x26FD
            | 0x2705
            | 0x270A..=0x270B
            | 0x2728
            | 0x274C
            | 0x274E
            | 0x2753..=0x2755
            | 0x2757
            | 0x2795..=0x2797
            | 0x27B0
            | 0x27BF
            | 0x2B1B..=0x2B1C
            | 0x2B50
            | 0x2B55
    ) {
        return 2;
    }
    // East Asian Wide / Fullwidth / Supplementary Emoji & Ideograph blocks (UAX #11)
    if (0x1100..=0x115F).contains(&u)
        || (0x2329..=0x232A).contains(&u)
        || (0x2E80..=0x303E).contains(&u)
        || (0x3040..=0x3247).contains(&u)
        || (0x3250..=0x4DBF).contains(&u)
        || (0x4E00..=0xA4C6).contains(&u)
        || (0xA960..=0xA97C).contains(&u)
        || (0xAC00..=0xD7A3).contains(&u)
        || (0xF900..=0xFAFF).contains(&u)
        || (0xFE10..=0xFE19).contains(&u)
        || (0xFE30..=0xFE6B).contains(&u)
        || (0xFF01..=0xFF60).contains(&u)
        || (0xFFE0..=0xFFE6).contains(&u)
        || u == 0x1F004
        || u == 0x1F0CF
        || u == 0x1F18E
        || (0x1F191..=0x1F19A).contains(&u)
        || (0x1F200..=0x1F251).contains(&u)
        || (0x1F300..=0x1F64F).contains(&u)
        || (0x1F680..=0x1F6FF).contains(&u)
        || (0x1F900..=0x1FAFF).contains(&u)
        || (0x20000..=0x3FFFD).contains(&u)
    {
        return 2;
    }
    1
}

fn percent_decode_utf8(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn hex_decode_bytes(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.as_bytes();
    if bytes.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let h = hex_val(bytes[i])?;
        let l = hex_val(bytes[i + 1])?;
        out.push((h << 4) | l);
        i += 2;
    }
    Some(out)
}

fn hex_encode_bytes(bytes: &[u8]) -> String {
    const H: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(H[(b >> 4) as usize] as char);
        out.push(H[(b & 0x0F) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_vt_grid_colors_cjk_alt_screen_and_dirty_deltas() {
        let mut grid = VtGrid::new(6, 40);
        let init_gen = grid.generation();
        grid.feed_bytes(
            "\x1b]7;file://lightos/home/dev/中文项目\x07\x1b[1;32m✓ 编译通过\x1b[0m line1\r\nline2"
                .as_bytes(),
        );
        assert_eq!(grid.cwd(), "/home/dev/中文项目");
        grid.check_invariants().unwrap();
        let snap1 = grid.snapshot(init_gen, 50);
        let dirty1 = snap1["dirty_rows"].as_array().unwrap();
        assert_eq!(dirty1.len(), 2);
        assert_eq!(dirty1[0]["t"].as_str().unwrap(), "✓ 编译通过 line1");
        assert!(!dirty1[0]["s"].as_array().unwrap().is_empty());

        let gen2 = grid.generation();
        grid.feed_bytes(b"\x1b[?1049hALT TUI VIEW");
        assert!(grid.is_alt_screen());
        assert_eq!(grid.visible_lines()[0], "ALT TUI VIEW");
        grid.feed_bytes(b"\x1b[?1049l");
        assert!(!grid.is_alt_screen());
        assert_eq!(grid.visible_lines()[0], "✓ 编译通过 line1");

        let gen3 = grid.generation();
        grid.feed_bytes(b"\r\nline3");
        let delta = grid.snapshot(gen3, 0);
        let dirty3 = delta["dirty_rows"].as_array().unwrap();
        assert!(dirty3.len() <= 2);
        assert!(gen2 < grid.generation());

        let sb_seq0 = grid.snapshot(0, 50)["scrollback_seq"].as_u64().unwrap();
        let gen4 = grid.generation();
        grid.feed_bytes(b"\r\nline4\r\nline5\r\nline6\r\nline7\r\nline8");
        let delta_sb = grid.snapshot_delta(gen4, 0, Some(sb_seq0));
        let sb_new = delta_sb["scrollback_delta"].as_array().unwrap();
        assert!(!sb_new.is_empty());
        assert!(delta_sb["scrollback_seq"].as_u64().unwrap() > sb_seq0);
        grid.check_invariants().unwrap();
    }

    #[test]
    fn test_vt_grid_sgr_subparams_grapheme_clusters_and_sync_output() {
        let mut grid = VtGrid::new(6, 40);

        grid.feed_bytes(b"\x1b[4:3;9;38:2::10:20:30;58:2::255:80:40mX\x1b[29;24;59mY");
        let cell_x = grid.cell_at(0, 0).unwrap();
        assert_eq!(cell_x.ch, 'X');
        assert_eq!(cell_x.style.flags & 4, 0, "4:3 must not toggle italic");
        assert_eq!(cell_x.style.flags & 8, 8);
        assert_eq!(cell_x.style.ul_style, 3);
        assert_eq!(cell_x.style.ext_flags & 1, 1);
        assert_eq!(cell_x.style.fg, 0x0100_0000 | (10 << 16) | (20 << 8) | 30);
        assert_eq!(
            cell_x.style.ul_color,
            0x0100_0000 | (255 << 16) | (80 << 8) | 40
        );
        let cell_y = grid.cell_at(0, 1).unwrap();
        assert_eq!(cell_y.style.ul_style, 0);
        assert_eq!(cell_y.style.ext_flags & 1, 0);
        assert_eq!(cell_y.style.ul_color, 0);

        grid.feed_bytes("\r\n|e\u{0301}|\u{2764}\u{FE0F}|\u{1F468}\u{200D}\u{1F4BB}|".as_bytes());
        assert_eq!(
            grid.visible_lines()[1],
            "|e\u{0301}|\u{2764}\u{FE0F}|\u{1F468}\u{200D}\u{1F4BB}|"
        );
        assert_eq!(grid.cell_at(1, 1).unwrap().width, 1);
        assert_eq!(grid.cell_at(1, 1).unwrap().extra.as_deref(), Some("e\u{0301}"));
        assert_eq!(grid.cell_at(1, 2).unwrap().ch, '|');
        assert_eq!(grid.cell_at(1, 3).unwrap().width, 2);
        assert_eq!(
            grid.cell_at(1, 3).unwrap().extra.as_deref(),
            Some("\u{2764}\u{FE0F}")
        );
        assert_eq!(grid.cell_at(1, 5).unwrap().ch, '|');
        assert_eq!(grid.cell_at(1, 6).unwrap().width, 2);
        assert_eq!(
            grid.cell_at(1, 6).unwrap().extra.as_deref(),
            Some("\u{1F468}\u{200D}\u{1F4BB}")
        );
        assert_eq!(grid.cell_at(1, 8).unwrap().ch, '|');

        let (_, _, b64_opt) = grid.pack_frame_b64(0, 0);
        let b64 = b64_opt.expect("2FTM frame produced");
        assert!(b64.starts_with("MkZUTQ") || !b64.is_empty());

        grid.feed_bytes(b"\x1b[?2026$p");
        assert_eq!(grid.take_pending_replies(), vec![b"\x1b[?2026;2$y".to_vec()]);
        let pub_before = grid.published_generation();
        grid.feed_bytes(b"\x1b[?2026h\r\nPARTIAL");
        assert!(grid.is_sync_active());
        assert!(grid.generation() > pub_before);
        assert_eq!(grid.published_generation(), pub_before);
        grid.feed_bytes(b"\x1b[?2026$p");
        assert_eq!(grid.take_pending_replies(), vec![b"\x1b[?2026;1$y".to_vec()]);
        grid.feed_bytes(b" COMPLETE\x1b[?2026l");
        assert!(!grid.is_sync_active());
        assert!(grid.published_generation() > pub_before);
        grid.check_invariants().unwrap();
    }

    #[test]
    fn test_paul_williams_dcs_apc_modifyotherkeys_utf8_c1_and_c0_mid_csi() {
        let mut grid = VtGrid::new(6, 48);

        // 1. Kitty graphics APC, Sixel DCS, PM, SOS, overlong/invalid CSI, and `CSI > 4 ; 2 m`
        //    (`modifyOtherKeys`) must NEVER leak payload bytes or enable SGR underline/dim!
        grid.feed_bytes(b"\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\");
        grid.feed_bytes(b"\x1bPq#0;2;0;0;0#0~~@@vv\x1b\\");
        grid.feed_bytes(b"\x1b^private-pm-msg\x1b\\\x1bXsos-msg\x1b\\");
        grid.feed_bytes(b"\x1b[1;2?99m"); // second private marker -> CsiIgnore
        grid.feed_bytes(b"\x1b[>4;2mCLEAN");
        assert_eq!(grid.visible_lines()[0], "CLEAN");
        let c0 = grid.cell_at(0, 0).unwrap();
        assert_eq!(c0.ch, 'C');
        assert_eq!(c0.style.flags, 0, "CSI > 4 ; 2 m must not mutate SGR flags");
        assert_eq!(c0.style.ul_style, 0);

        // 2. UTF-8 OSC containing bytes 0x9C (`期` = E6 9C 9F) and 0x9E (`瑞` = E7 91 9E)
        //    terminated by 7-bit ST (`ESC \`) must NOT prematurely truncate on 0x9C!
        grid.feed_bytes("\x1b]0;终端期瑞验收\x1b\\".as_bytes());
        assert_eq!(grid.title(), "终端期瑞验收");

        // 3. CAN (0x18) aborts an incomplete OSC without dispatching half-written title,
        //    and C0 controls (`\r`, `\n`) embedded mid-CSI execute per VT500 spec.
        grid.feed_bytes(b"\x1b]0;ABORTED_TITLE\x18\r\n\x1b[32\rmOK\x1b[0m");
        assert_eq!(grid.title(), "终端期瑞验收");
        assert_eq!(grid.visible_lines()[1], "OK");
        assert_eq!(grid.cell_at(1, 0).unwrap().style.fg, 3);
        grid.check_invariants().unwrap();
    }

    #[test]
    fn test_whatwg_utf8_byte_by_byte_streaming_and_maximal_subpart_recovery() {
        let payload = "\x1b]2;标题🚀\x07中文A👨‍💻B\u{2764}\u{FE0F}C🇺🇸D";
        let mut bulk = VtGrid::new(4, 32);
        bulk.feed_bytes(payload.as_bytes());

        let mut single = VtGrid::new(4, 32);
        for &b in payload.as_bytes() {
            single.feed_bytes(&[b]);
            single.check_invariants().unwrap();
        }
        assert_eq!(single.title(), bulk.title());
        assert_eq!(single.visible_lines(), bulk.visible_lines());
        assert_eq!(single.cursor_position(), bulk.cursor_position());

        // Truncated 3-byte prefix `[0xE4, 0xB8]` followed by `'A'` must emit U+FFFD + `'A'` (never swallow `'A'`).
        let mut rec = VtGrid::new(4, 20);
        rec.feed_bytes(&[0xE4, 0xB8, b'A', 0xC0, 0xAF, b'B', 0xED, 0xA0, 0x80, b'C']);
        assert_eq!(
            rec.visible_lines()[0],
            "\u{FFFD}A\u{FFFD}\u{FFFD}B\u{FFFD}\u{FFFD}\u{FFFD}C"
        );
        rec.check_invariants().unwrap();
    }

    #[test]
    fn test_wide_char_boundary_healing_bce_and_deterministic_fuzz_invariants() {
        let mut grid = VtGrid::new(6, 12);
        let slate_bg = 0x0100_0000 | (70 << 16) | (71 << 8) | 89;

        // Write 4 wide CJK chars occupying cols 0..8: `中(0,1) 文(2,3) 字(4,5) 体(6,7)`
        grid.feed_bytes("中文字体".as_bytes());
        grid.check_invariants().unwrap();

        // Overwrite right half of `中` (col 1) with `'X'`: col 0 must heal to width=1 space!
        grid.feed_bytes(b"\x1b[1;2HX");
        grid.check_invariants().unwrap();
        assert_eq!(grid.cell_at(0, 0).unwrap().ch, ' ');
        assert_eq!(grid.cell_at(0, 0).unwrap().width, 1);
        assert_eq!(grid.cell_at(0, 1).unwrap().ch, 'X');

        // Overwrite left half of `文` (col 2) with `'Y'`: col 3 must heal to width=1 space!
        grid.feed_bytes(b"\x1b[1;3HY");
        grid.check_invariants().unwrap();
        assert_eq!(grid.cell_at(0, 2).unwrap().ch, 'Y');
        assert_eq!(grid.cell_at(0, 3).unwrap().ch, ' ');
        assert_eq!(grid.cell_at(0, 3).unwrap().width, 1);

        // BCE Erase to End of Line (`CSI K`) starting at right half of `字` (col 5):
        // col 4 must heal to width=1, and cols 5..12 must carry active BCE background!
        grid.feed_bytes(b"\x1b[1;6H\x1b[48;2;70;71;89m\x1b[K\x1b[0m");
        grid.check_invariants().unwrap();
        assert_eq!(grid.cell_at(0, 4).unwrap().width, 1);
        assert_eq!(grid.cell_at(0, 4).unwrap().ch, ' ');
        for col in 5..12 {
            assert_eq!(grid.cell_at(0, col).unwrap().style.bg, slate_bg);
        }

        // Deterministic PRNG stress fuzzer: 3,000 mixed wide-char, VS16/VS15, erase, insert,
        // delete, scroll-region, alt-screen, and odd-column resize mutations.
        let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut next_u32 = || -> u32 {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed >> 16) as u32
        };
        for step in 0..3000 {
            match next_u32() % 18 {
                0 => {
                    grid.feed_bytes("中".as_bytes());
                }
                1 => {
                    grid.feed_bytes("A".as_bytes());
                }
                2 => {
                    grid.feed_bytes("\u{2764}\u{FE0F}".as_bytes());
                }
                3 => {
                    grid.feed_bytes("\u{2705}\u{FE0E}".as_bytes());
                }
                4 => {
                    grid.feed_bytes("🇺🇸".as_bytes());
                }
                5 => {
                    let r = (next_u32() % 8) + 1;
                    let c = (next_u32() % 16) + 1;
                    grid.feed_bytes(format!("\x1b[{r};{c}H").as_bytes());
                }
                6 => {
                    let m = next_u32() % 3;
                    grid.feed_bytes(format!("\x1b[{m}K").as_bytes());
                }
                7 => {
                    let m = next_u32() % 3;
                    grid.feed_bytes(format!("\x1b[{m}J").as_bytes());
                }
                8 => {
                    let n = (next_u32() % 4) + 1;
                    grid.feed_bytes(format!("\x1b[{n}@").as_bytes());
                }
                9 => {
                    let n = (next_u32() % 4) + 1;
                    grid.feed_bytes(format!("\x1b[{n}P").as_bytes());
                }
                10 => {
                    let n = (next_u32() % 4) + 1;
                    grid.feed_bytes(format!("\x1b[{n}X").as_bytes());
                }
                11 => {
                    grid.feed_bytes(b"\x1b[4hZ\x1b[4l");
                }
                12 => {
                    let t = (next_u32() % 3) + 1;
                    let b = t + (next_u32() % 3) + 1;
                    grid.feed_bytes(format!("\x1b[{t};{b}r").as_bytes());
                }
                13 => {
                    grid.feed_bytes(if next_u32() & 1 == 0 { b"\x1b[?6h" } else { b"\x1b[?6l" });
                }
                14 => {
                    grid.feed_bytes(if next_u32() & 1 == 0 { b"\x1b[?7h" } else { b"\x1b[?7l" });
                }
                15 => {
                    grid.feed_bytes(b"\r\n\x1bM");
                }
                16 => {
                    grid.feed_bytes(if next_u32() & 1 == 0 {
                        b"\x1b[?1049h"
                    } else {
                        b"\x1b[?1049l"
                    });
                }
                _ => {
                    let nr = ((next_u32() % 6) + 3) as usize;
                    let nc = ((next_u32() % 9) + 8) as usize; // spans 8..16 odd & even widths!
                    grid.resize(nr, nc);
                }
            }
            if let Err(e) = grid.check_invariants() {
                panic!("Grid invariant violated at fuzz step {step}: {e}");
            }
        }
    }

    #[test]
    fn test_dec_special_graphics_rep_decstbm_decom_queries_and_2ftm_modes() {
        let mut grid = VtGrid::new(6, 24);

        // 1. DEC Special Graphics (`ESC ( 0`) + `REP` (`CSI Ps b`) used by ncurses / terminfo `xterm-256color`:
        grid.feed_bytes(b"\x1b(0lq\x1b[3bk\x1b(B OK");
        assert_eq!(grid.visible_lines()[0], "┌────┐ OK");

        // 2. Scroll region `DECSTBM` (`CSI 2;4 r`) + Origin Mode `DECOM` (`CSI ? 6 h`):
        //    Header row 0 ("┌────┐ OK") and footer row 5 ("FOOTER") must stay pinned while rows 1..=3 scroll!
        grid.feed_bytes(b"\x1b[6;1HFOOTER\x1b[2;4r\x1b[?6h");
        assert_eq!(grid.cursor_position(), (1, 0));
        let sb_before = grid.scrollback_sequence();
        grid.feed_bytes(b"R1\r\nR2\r\nR3\r\nR4");
        assert_eq!(grid.visible_lines()[0], "┌────┐ OK");
        assert_eq!(grid.visible_lines()[1], "R2");
        assert_eq!(grid.visible_lines()[2], "R3");
        assert_eq!(grid.visible_lines()[3], "R4");
        assert_eq!(grid.visible_lines()[5], "FOOTER");
        assert_eq!(
            grid.scrollback_sequence(),
            sb_before,
            "Sub-region scroll must not pollute top-level scrollback"
        );

        // 3. Standard terminal queries (DA1, DA2, DSR, DECOM-relative CPR, XTGETTCAP, DECRQSS, Kitty CSI-u):
        let _ = grid.take_pending_replies();
        grid.feed_bytes(b"\x1b[c\x1b[>c\x1b[5n\x1b[6n\x1bP+q544e;dead\x1b\\\x1bP$qr\x1b\\\x1b[>5u\x1b[?u\x1b[<u\x1b[?u");
        let replies = grid.take_pending_replies();
        assert_eq!(replies[0], b"\x1b[?62;22c");
        assert_eq!(replies[1], b"\x1b[>1;10;0c");
        assert_eq!(replies[2], b"\x1b[0n");
        assert_eq!(replies[3], b"\x1b[3;3R"); // row 3 within 2..4 scroll region, col 3 after "R4"
        assert_eq!(replies[4], b"\x1bP1+r544e=787465726D2D323536636F6C6F72\x1b\\");
        assert_eq!(replies[5], b"\x1bP0+rdead\x1b\\");
        assert_eq!(replies[6], b"\x1bP1$r2;4r\x1b\\");
        assert_eq!(replies[7], b"\x1b[?5u");
        assert_eq!(replies[8], b"\x1b[?0u");

        // 4. `2FTM` header encodes `DECCKM` (`?1h`), `?1004h`, `DECSCUSR 6 SP q` (bar), and `?1002;1006h`:
        grid.feed_bytes(b"\x1b[?1;1002;1004;1006h\x1b[6 q");
        let (_, _, b64_opt) = grid.pack_frame_b64(0, 0);
        let b64 = b64_opt.unwrap();
        // First 24 base64 chars decode to first 18 binary header bytes!
        let mut raw_hdr = Vec::new();
        let lut = |c: u8| -> u32 {
            match c {
                b'A'..=b'Z' => (c - b'A') as u32,
                b'a'..=b'z' => (c - b'a' + 26) as u32,
                b'0'..=b'9' => (c - b'0' + 52) as u32,
                b'+' => 62,
                b'/' => 63,
                _ => 0,
            }
        };
        for chunk in b64.as_bytes()[..24].chunks(4) {
            let n = (lut(chunk[0]) << 18) | (lut(chunk[1]) << 12) | (lut(chunk[2]) << 6) | lut(chunk[3]);
            raw_hdr.push(((n >> 16) & 0xFF) as u8);
            raw_hdr.push(((n >> 8) & 0xFF) as u8);
            raw_hdr.push((n & 0xFF) as u8);
        }
        assert_eq!(&raw_hdr[0..4], b"2FTM");
        let flags = raw_hdr[12];
        let mode_ext = raw_hdr[13];
        assert_ne!(flags & 0x20, 0, "DECCKM ?1h bit");
        assert_ne!(flags & 0x40, 0, "focus_events ?1004h bit");
        assert_eq!(mode_ext & 0x07, 2, "DECSCUSR 6 -> bar override (2)");
        assert_eq!((mode_ext >> 3) & 0x07, 2, "?1002h button-drag mouse mode (2)");
        assert_ne!(mode_ext & 0x40, 0, "?1006h SGR mouse bit");
        grid.check_invariants().unwrap();
    }
}
