//! C-ABI bridge between `brush-parser` and the Hourglass Bash Frontend (`ddlj.wasm`).
//! Encodes `brush_parser::ast::Program` into the flat little-endian `BSH1` wire format
//! so Zig's `ast_wire.zig` decodes it in a single pass with zero per-node FFI calls.

use brush_parser::ast;
use brush_parser::{ParseError, ParserOptions, TokenizerError, TokenizerOptions, parse_tokens, uncached_tokenize_str};

#[cfg(target_arch = "wasm32")]
mod wasm_alloc {
    use core::alloc::{GlobalAlloc, Layout};

    unsafe extern "C" {
        fn ddlj_rust_alloc(size: usize, align: usize) -> *mut u8;
        fn ddlj_rust_free(ptr: *mut u8, size: usize, align: usize);
        fn ddlj_rust_realloc(
            ptr: *mut u8,
            old_size: usize,
            align: usize,
            new_size: usize,
        ) -> *mut u8;
    }

    struct ZigLinearAlloc;

    unsafe impl GlobalAlloc for ZigLinearAlloc {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            unsafe { ddlj_rust_alloc(layout.size(), layout.align()) }
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            unsafe { ddlj_rust_free(ptr, layout.size(), layout.align()) }
        }

        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            unsafe { ddlj_rust_realloc(ptr, layout.size(), layout.align(), new_size) }
        }
    }

    #[global_allocator]
    static ALLOC: ZigLinearAlloc = ZigLinearAlloc;
}

pub const STATUS_COMPLETE: u32 = 0;
pub const STATUS_EMPTY: u32 = 1;
pub const STATUS_INCOMPLETE: u32 = 2;
pub const STATUS_SYNTAX_ERROR: u32 = 3;
pub const STATUS_INTERNAL_ERROR: u32 = 4;

pub const FLAG_POSIX_MODE: u32 = 1 << 0;
pub const FLAG_EXTGLOB: u32 = 1 << 1;

const OP_SEQ: u8 = 0;
const OP_AND_IF: u8 = 1;
const OP_OR_IF: u8 = 2;
const OP_BG: u8 = 3;

const CMD_SIMPLE: u8 = 0;
const CMD_IF: u8 = 1;
const CMD_WHILE: u8 = 2;
const CMD_FOR: u8 = 3;
const CMD_SUBSHELL: u8 = 4;
const CMD_GROUP: u8 = 5;
const CMD_FUNC_DEF: u8 = 6;
const CMD_CASE: u8 = 7;
const CMD_ARITH: u8 = 8;

const REDIR_OUT_TRUNC: u8 = 0;
const REDIR_OUT_APPEND: u8 = 1;
const REDIR_IN_FILE: u8 = 2;
const REDIR_ERR_TRUNC: u8 = 3;
const REDIR_ERR_APPEND: u8 = 4;
const REDIR_ERR_TO_OUT: u8 = 5;
const REDIR_HEREDOC: u8 = 6;
const REDIR_HEREDOC_LITERAL: u8 = 7;
const REDIR_HERESTRING: u8 = 8;

#[repr(C)]
pub struct BrushParseResult {
    pub status: u32,
    pub out_len: u32,
    pub out_ptr: *mut u8,
}

fn is_incomplete_tok_err(err: &TokenizerError) -> bool {
    matches!(
        err,
        TokenizerError::UnterminatedEscapeSequence
            | TokenizerError::UnterminatedSingleQuote(_)
            | TokenizerError::UnterminatedAnsiCQuote(_)
            | TokenizerError::UnterminatedDoubleQuote(_)
            | TokenizerError::UnterminatedBackquote(_)
            | TokenizerError::UnterminatedExtendedGlob(_)
            | TokenizerError::UnterminatedVariable
            | TokenizerError::UnterminatedCommandSubstitution
            | TokenizerError::UnterminatedExpansion
            | TokenizerError::MissingHereTagAtEndOfInput
            | TokenizerError::UnterminatedHereDocuments(_, _)
    )
}

fn parser_opts(flags: u32) -> ParserOptions {
    let mut opts = ParserOptions::default();
    if (flags & FLAG_POSIX_MODE) != 0 {
        opts.sh_mode = true;
    }
    if (flags & FLAG_EXTGLOB) != 0 {
        opts.enable_extended_globbing = true;
    }
    opts
}

fn tokenizer_opts(flags: u32) -> TokenizerOptions {
    let mut opts = TokenizerOptions::default();
    if (flags & FLAG_POSIX_MODE) != 0 {
        opts.posix_mode = true;
    }
    if (flags & FLAG_EXTGLOB) != 0 {
        opts.enable_extended_globbing = true;
    }
    opts
}

struct WireWriter {
    buf: Vec<u8>,
}

impl WireWriter {
    fn new() -> Self {
        let mut buf = Vec::with_capacity(256);
        buf.extend_from_slice(b"BSH1");
        Self { buf }
    }

    fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn write_str(&mut self, s: &str) {
        self.write_u32(s.len() as u32);
        self.buf.extend_from_slice(s.as_bytes());
    }

    fn write_program(&mut self, prog: &ast::Program) {
        let mut flat: Vec<(u8, &ast::Pipeline)> = Vec::new();
        for cc in &prog.complete_commands {
            collect_compound_list(cc, &mut flat);
        }
        self.write_flat_list(&flat);
    }

    fn write_compound_list(&mut self, cl: &ast::CompoundList) {
        let mut flat: Vec<(u8, &ast::Pipeline)> = Vec::new();
        collect_compound_list(cl, &mut flat);
        self.write_flat_list(&flat);
    }

    fn write_flat_list(&mut self, items: &[(u8, &ast::Pipeline)]) {
        self.write_u32(items.len() as u32);
        for (op, pipe) in items {
            self.write_u8(*op);
            self.write_pipeline(pipe);
        }
    }

    fn write_pipeline(&mut self, pipe: &ast::Pipeline) {
        self.write_u8(u8::from(pipe.bang));
        self.write_u32(pipe.seq.len() as u32);
        for cmd in &pipe.seq {
            self.write_command(cmd);
        }
    }

    fn write_command(&mut self, cmd: &ast::Command) {
        match cmd {
            ast::Command::Simple(sc) => self.write_simple(sc),
            ast::Command::Compound(cc, _redirs) => self.write_compound(cc),
            ast::Command::Function(fd) => {
                self.write_u8(CMD_FUNC_DEF);
                self.write_str(&fd.fname.value);
                let body_str = fd.body.to_string();
                self.write_str(&body_str);
            }
        }
    }

    fn write_simple(&mut self, sc: &ast::SimpleCommand) {
        self.write_u8(CMD_SIMPLE);
        let mut assigns: Vec<(String, String)> = Vec::new();
        let mut words: Vec<String> = Vec::new();
        let mut redirs: Vec<(u8, String)> = Vec::new();

        if let Some(prefix) = &sc.prefix {
            for item in &prefix.0 {
                match item {
                    ast::CommandPrefixOrSuffixItem::AssignmentWord(a, _w) => {
                        let mut name = a.name.to_string();
                        if a.append {
                            name.push('+');
                        }
                        let val = a.value.to_string();
                        assigns.push((name, val));
                    }
                    ast::CommandPrefixOrSuffixItem::Word(w) => words.push(w.value.clone()),
                    ast::CommandPrefixOrSuffixItem::IoRedirect(r) => push_redir(r, &mut redirs),
                    ast::CommandPrefixOrSuffixItem::ProcessSubstitution(k, sub) => {
                        words.push(format!("{k}({sub})"));
                    }
                }
            }
        }
        if let Some(w) = &sc.word_or_name {
            words.push(w.value.clone());
        }
        if let Some(suffix) = &sc.suffix {
            for item in &suffix.0 {
                match item {
                    ast::CommandPrefixOrSuffixItem::Word(w) => words.push(w.value.clone()),
                    ast::CommandPrefixOrSuffixItem::AssignmentWord(_a, w) => {
                        words.push(w.value.clone());
                    }
                    ast::CommandPrefixOrSuffixItem::IoRedirect(r) => push_redir(r, &mut redirs),
                    ast::CommandPrefixOrSuffixItem::ProcessSubstitution(k, sub) => {
                        words.push(format!("{k}({sub})"));
                    }
                }
            }
        }

        self.write_u32(assigns.len() as u32);
        for (name, val) in &assigns {
            self.write_str(name);
            self.write_str(val);
        }
        self.write_u32(words.len() as u32);
        for w in &words {
            self.write_str(w);
        }
        self.write_u32(redirs.len() as u32);
        for (rk, tgt) in &redirs {
            self.write_u8(*rk);
            self.write_str(tgt);
        }
    }

    fn write_compound(&mut self, cc: &ast::CompoundCommand) {
        match cc {
            ast::CompoundCommand::IfClause(ic) => {
                let elses = ic.elses.as_deref().unwrap_or(&[]);
                self.write_if_chain(&ic.condition, &ic.then, elses);
            }
            ast::CompoundCommand::WhileClause(wc) => {
                self.write_u8(CMD_WHILE);
                self.write_u8(0); // is_until = false
                self.write_u8(1);
                self.write_compound_list(&wc.0);
                self.write_u8(1);
                self.write_compound_list(&wc.1.list);
            }
            ast::CompoundCommand::UntilClause(uc) => {
                self.write_u8(CMD_WHILE);
                self.write_u8(1); // is_until = true
                self.write_u8(1);
                self.write_compound_list(&uc.0);
                self.write_u8(1);
                self.write_compound_list(&uc.1.list);
            }
            ast::CompoundCommand::ForClause(fc) => {
                self.write_u8(CMD_FOR);
                self.write_str(&fc.variable_name);
                match &fc.values {
                    Some(vals) => {
                        self.write_u8(1);
                        self.write_u32(vals.len() as u32);
                        for v in vals {
                            self.write_str(&v.value);
                        }
                    }
                    None => {
                        self.write_u8(0);
                        self.write_u32(0);
                    }
                }
                self.write_u8(1);
                self.write_compound_list(&fc.body.list);
            }
            ast::CompoundCommand::Subshell(sub) => {
                self.write_u8(CMD_SUBSHELL);
                self.write_u8(1);
                self.write_compound_list(&sub.list);
            }
            ast::CompoundCommand::BraceGroup(bg) => {
                self.write_u8(CMD_GROUP);
                self.write_u8(1);
                self.write_compound_list(&bg.list);
            }
            ast::CompoundCommand::CaseClause(cc_cmd) => {
                self.write_u8(CMD_CASE);
                self.write_str(&cc_cmd.value.value);
                self.write_u32(cc_cmd.cases.len() as u32);
                for arm in &cc_cmd.cases {
                    self.write_u32(arm.patterns.len() as u32);
                    for p in &arm.patterns {
                        self.write_str(&p.value);
                    }
                    if let Some(body) = &arm.cmd {
                        self.write_u8(1);
                        self.write_compound_list(body);
                    } else {
                        self.write_u8(0);
                    }
                }
            }
            ast::CompoundCommand::Arithmetic(ac) => {
                self.write_u8(CMD_ARITH);
                self.write_str(&ac.expr.value);
            }
            ast::CompoundCommand::ArithmeticForClause(afc) => {
                // Lower `for ((init; cond; update)); do body; done` cleanly into
                // `{ ((init)); while ((cond)); do body; ((update)); done; }` until
                // Increment 2 adds native `for_arith_stmt` lowering in `runtime.zig`.
                self.write_u8(CMD_GROUP);
                self.write_u8(1);
                let has_init = afc.initializer.is_some();
                self.write_u32(if has_init { 2 } else { 1 });
                if let Some(init) = &afc.initializer {
                    self.write_u8(OP_SEQ);
                    self.write_u8(0);
                    self.write_u32(1);
                    self.write_u8(CMD_ARITH);
                    self.write_str(&init.value);
                }
                self.write_u8(OP_SEQ);
                self.write_u8(0);
                self.write_u32(1);
                self.write_u8(CMD_WHILE);
                self.write_u8(0);
                self.write_u8(1);
                // condition list
                self.write_u32(1);
                self.write_u8(OP_SEQ);
                self.write_u8(0);
                self.write_u32(1);
                self.write_u8(CMD_ARITH);
                if let Some(cond) = &afc.condition {
                    self.write_str(&cond.value);
                } else {
                    self.write_str("1");
                }
                // body + updater
                self.write_u8(1);
                let mut body_items: Vec<(u8, &ast::Pipeline)> = Vec::new();
                collect_compound_list(&afc.body.list, &mut body_items);
                let has_upd = afc.updater.is_some();
                self.write_u32((body_items.len() + usize::from(has_upd)) as u32);
                for (op, pipe) in &body_items {
                    self.write_u8(*op);
                    self.write_pipeline(pipe);
                }
                if let Some(upd) = &afc.updater {
                    self.write_u8(OP_SEQ);
                    self.write_u8(0);
                    self.write_u32(1);
                    self.write_u8(CMD_ARITH);
                    self.write_str(&upd.value);
                }
            }
            ast::CompoundCommand::ExtendedTest(et) => {
                self.write_u8(CMD_SIMPLE);
                self.write_u32(0); // assigns
                let mut toks: Vec<String> = Vec::new();
                toks.push("[[".to_string());
                flatten_ext_test(&et.expr, &mut toks);
                toks.push("]]".to_string());
                self.write_u32(toks.len() as u32);
                for t in &toks {
                    self.write_str(t);
                }
                self.write_u32(0); // redirs
            }
            ast::CompoundCommand::Coprocess(cp) => {
                self.write_command(&cp.body);
            }
        }
    }

    fn write_if_chain(
        &mut self,
        cond: &ast::CompoundList,
        then_body: &ast::CompoundList,
        elses: &[ast::ElseClause],
    ) {
        self.write_u8(CMD_IF);
        self.write_u8(1);
        self.write_compound_list(cond);
        self.write_u8(1);
        self.write_compound_list(then_body);
        if elses.is_empty() {
            self.write_u8(0);
        } else {
            self.write_u8(1);
            let first = &elses[0];
            if let Some(elif_cond) = &first.condition {
                // Wrap nested `elif` as a 1-entry List containing an `if_stmt`.
                self.write_u32(1);
                self.write_u8(OP_SEQ);
                self.write_u8(0); // negated = false
                self.write_u32(1); // 1 command
                self.write_if_chain(elif_cond, &first.body, &elses[1..]);
            } else {
                self.write_compound_list(&first.body);
            }
        }
    }
}

fn flatten_ext_test(expr: &ast::ExtendedTestExpr, out: &mut Vec<String>) {
    match expr {
        ast::ExtendedTestExpr::And(l, r) => {
            flatten_ext_test(l, out);
            out.push("&&".to_string());
            flatten_ext_test(r, out);
        }
        ast::ExtendedTestExpr::Or(l, r) => {
            flatten_ext_test(l, out);
            out.push("||".to_string());
            flatten_ext_test(r, out);
        }
        ast::ExtendedTestExpr::Not(inner) => {
            out.push("!".to_string());
            flatten_ext_test(inner, out);
        }
        ast::ExtendedTestExpr::Parenthesized(inner) => {
            out.push("(".to_string());
            flatten_ext_test(inner, out);
            out.push(")".to_string());
        }
        ast::ExtendedTestExpr::UnaryTest(pred, w) => {
            out.push(pred.to_string());
            out.push(w.value.clone());
        }
        ast::ExtendedTestExpr::BinaryTest(pred, l, r) => {
            out.push(l.value.clone());
            out.push(pred.to_string());
            out.push(r.value.clone());
        }
    }
}

fn collect_compound_list<'a>(
    cl: &'a ast::CompoundList,
    out: &mut Vec<(u8, &'a ast::Pipeline)>,
) {
    for item in &cl.0 {
        let tail_op = match item.1 {
            ast::SeparatorOperator::Async => OP_BG,
            ast::SeparatorOperator::Sequence => OP_SEQ,
        };
        let aol = &item.0;
        if aol.additional.is_empty() {
            out.push((tail_op, &aol.first));
        } else {
            let first_op = match &aol.additional[0] {
                ast::AndOr::And(_) => OP_AND_IF,
                ast::AndOr::Or(_) => OP_OR_IF,
            };
            out.push((first_op, &aol.first));
            for (idx, ao) in aol.additional.iter().enumerate() {
                let next_op = if idx + 1 < aol.additional.len() {
                    match &aol.additional[idx + 1] {
                        ast::AndOr::And(_) => OP_AND_IF,
                        ast::AndOr::Or(_) => OP_OR_IF,
                    }
                } else {
                    tail_op
                };
                let p = match ao {
                    ast::AndOr::And(p) | ast::AndOr::Or(p) => p,
                };
                out.push((next_op, p));
            }
        }
    }
}

fn strip_leading_tabs(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for line in s.split_inclusive('\n') {
        out.push_str(line.trim_start_matches('\t'));
    }
    out
}

fn push_redir(r: &ast::IoRedirect, out: &mut Vec<(u8, String)>) {
    match r {
        ast::IoRedirect::File(fd, kind, target) => {
            let fd_num = fd.unwrap_or(match kind {
                ast::IoFileRedirectKind::Read
                | ast::IoFileRedirectKind::ReadAndWrite
                | ast::IoFileRedirectKind::DuplicateInput => 0,
                _ => 1,
            });
            match kind {
                ast::IoFileRedirectKind::Write | ast::IoFileRedirectKind::Clobber => {
                    let rk = if fd_num == 2 { REDIR_ERR_TRUNC } else { REDIR_OUT_TRUNC };
                    out.push((rk, target.to_string()));
                }
                ast::IoFileRedirectKind::Append => {
                    let rk = if fd_num == 2 { REDIR_ERR_APPEND } else { REDIR_OUT_APPEND };
                    out.push((rk, target.to_string()));
                }
                ast::IoFileRedirectKind::Read | ast::IoFileRedirectKind::ReadAndWrite => {
                    out.push((REDIR_IN_FILE, target.to_string()));
                }
                ast::IoFileRedirectKind::DuplicateOutput => {
                    let tgt = target.to_string();
                    if fd_num == 2 && tgt == "1" {
                        out.push((REDIR_ERR_TO_OUT, String::new()));
                    } else {
                        out.push((REDIR_OUT_TRUNC, tgt));
                    }
                }
                ast::IoFileRedirectKind::DuplicateInput => {
                    out.push((REDIR_IN_FILE, target.to_string()));
                }
            }
        }
        ast::IoRedirect::HereDocument(_, hd) => {
            let rk = if hd.requires_expansion {
                REDIR_HEREDOC
            } else {
                REDIR_HEREDOC_LITERAL
            };
            let doc = if hd.remove_tabs {
                strip_leading_tabs(&hd.doc.value)
            } else {
                hd.doc.value.clone()
            };
            out.push((rk, doc));
        }
        ast::IoRedirect::HereString(_, w) => {
            out.push((REDIR_HERESTRING, w.value.clone()));
        }
        ast::IoRedirect::OutputAndError(w, append) => {
            let rk = if *append { REDIR_OUT_APPEND } else { REDIR_OUT_TRUNC };
            out.push((rk, w.value.clone()));
            out.push((REDIR_ERR_TO_OUT, String::new()));
        }
    }
}

fn into_boxed_buf(mut v: Vec<u8>) -> (*mut u8, u32) {
    v.shrink_to_fit();
    let len = v.len() as u32;
    let boxed = v.into_boxed_slice();
    let ptr = Box::into_raw(boxed) as *mut u8;
    (ptr, len)
}

fn parse_internal(src: &str, flags: u32) -> (u32, Vec<u8>) {
    let tok_opts = tokenizer_opts(flags);
    let tokens = match uncached_tokenize_str(src, &tok_opts) {
        Ok(t) => t,
        Err(e) => {
            let st = if is_incomplete_tok_err(&e) {
                STATUS_INCOMPLETE
            } else {
                STATUS_SYNTAX_ERROR
            };
            return (st, e.to_string().into_bytes());
        }
    };
    if tokens.is_empty() {
        return (STATUS_EMPTY, Vec::new());
    }
    let opts = parser_opts(flags);
    match parse_tokens(&tokens, &opts) {
        Ok(prog) => {
            if prog.complete_commands.is_empty() {
                return (STATUS_EMPTY, Vec::new());
            }
            let mut w = WireWriter::new();
            w.write_program(&prog);
            (STATUS_COMPLETE, w.buf)
        }
        Err(ParseError::ParsingAtEndOfInput) => {
            (STATUS_INCOMPLETE, b"unexpected end of input".to_vec())
        }
        Err(e) => (STATUS_SYNTAX_ERROR, e.to_string().into_bytes()),
    }
}

/// Parses a Bash/POSIX script into a `BSH1` flat binary AST buffer.
/// Caller must release `out_ptr` via `brush_free_buf(out_ptr, out_len)` when `out_ptr != null`.
#[unsafe(no_mangle)]
pub extern "C" fn brush_parse_script(
    src_ptr: *const u8,
    src_len: u32,
    flags: u32,
) -> BrushParseResult {
    if src_ptr.is_null() && src_len > 0 {
        return BrushParseResult {
            status: STATUS_INTERNAL_ERROR,
            out_len: 0,
            out_ptr: core::ptr::null_mut(),
        };
    }
    let slice = if src_len == 0 {
        &[]
    } else {
        unsafe { core::slice::from_raw_parts(src_ptr, src_len as usize) }
    };
    let Ok(src) = core::str::from_utf8(slice) else {
        let (ptr, len) = into_boxed_buf(b"invalid UTF-8 input".to_vec());
        return BrushParseResult {
            status: STATUS_SYNTAX_ERROR,
            out_len: len,
            out_ptr: ptr,
        };
    };
    let (status, bytes) = parse_internal(src, flags);
    if bytes.is_empty() {
        return BrushParseResult {
            status,
            out_len: 0,
            out_ptr: core::ptr::null_mut(),
        };
    }
    let (ptr, len) = into_boxed_buf(bytes);
    BrushParseResult {
        status,
        out_len: len,
        out_ptr: ptr,
    }
}

/// Fast completeness classifier for interactive REPL loops.
#[unsafe(no_mangle)]
pub extern "C" fn brush_check_completeness(
    src_ptr: *const u8,
    src_len: u32,
    flags: u32,
) -> u32 {
    if src_ptr.is_null() && src_len > 0 {
        return STATUS_INTERNAL_ERROR;
    }
    let slice = if src_len == 0 {
        &[]
    } else {
        unsafe { core::slice::from_raw_parts(src_ptr, src_len as usize) }
    };
    let Ok(src) = core::str::from_utf8(slice) else {
        return STATUS_SYNTAX_ERROR;
    };
    let (status, _) = parse_internal(src, flags);
    status
}

/// Frees a buffer previously returned in `BrushParseResult.out_ptr`.
#[unsafe(no_mangle)]
pub extern "C" fn brush_free_buf(ptr: *mut u8, len: u32) {
    if ptr.is_null() || len == 0 {
        return;
    }
    unsafe {
        let slice = core::ptr::slice_from_raw_parts_mut(ptr, len as usize);
        drop(Box::from_raw(slice));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_complete_empty_incomplete_and_syntax_error() {
        let (st, buf) = parse_internal("echo hello | tr a-z A-Z\n", 0);
        assert_eq!(st, STATUS_COMPLETE);
        assert_eq!(&buf[0..4], b"BSH1");

        let (st_empty, _) = parse_internal("   # just a comment\n", 0);
        assert_eq!(st_empty, STATUS_EMPTY);

        let (st_inc, _) = parse_internal("if true; then\n  echo hi\n", 0);
        assert_eq!(st_inc, STATUS_INCOMPLETE);

        let (st_q, _) = parse_internal("echo \"unterminated", 0);
        assert_eq!(st_q, STATUS_INCOMPLETE);

        let (st_err, msg) = parse_internal("fi\n", 0);
        assert_eq!(st_err, STATUS_SYNTAX_ERROR);
        assert!(!msg.is_empty());
    }

    #[test]
    fn parses_heredoc_and_elif_and_arith_for() {
        let script = r#"
if false; then
  echo no
elif true; then
  cat <<'EOF'
hello
world
EOF
else
  echo never
fi
for ((i=0; i<3; i=i+1)); do
  echo $i
done
"#;
        let (st, buf) = parse_internal(script, 0);
        assert_eq!(st, STATUS_COMPLETE);
        assert!(buf.len() > 20);
    }
}
