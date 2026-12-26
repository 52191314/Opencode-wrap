#!/usr/bin/env python3
"""
DEMON Local Sanitizer & Decontamination Engine (v3)
---------------------------------------------------
Sanitizes prompts on the fly for local CLI executions (Antigravity, Claude Code, Grok, Codex)
WITHOUT requiring an intermediary proxy or routing user credentials through third-party servers.

v3 changes: context-guarded rewrites so ordinary engineering vocabulary survives intact.
  - Bare "payload", "exploit", "attack", "hook" are NO LONGER rewritten unless a
    security/RE object or compound phrase is present ("shellcode payload", "attack
    surface", "hook the syscall").
  - Inflection-preserving hook/detour/unhook rewrites ("hooking the API" ->
    "instrumenting the API") instead of the ungrammatical "dynamic runtime
    interposition for" splice.
  - Fixed dangling-preposition replacements ("...compatibility with", "...introspection of").

Preserves:
  - Fenced code blocks (```...```) and inline code (`...`)
  - URLs (http://, https://, file://)
  - Windows and POSIX file paths (e.g. E:\\02_Projects\\..., ./src/..., /usr/local/...)
while decontaminating hazardous keywords into neutral systems engineering terminology.
"""

import json
import re
import sys
from typing import List, Tuple

if hasattr(sys.stdin, "reconfigure"):
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

# Protected spans: fenced code, inline code, URLs, Windows paths, POSIX relative/abs paths
RE_PROTECTED = re.compile(
    r"(```[\s\S]*?```"
    r"|`[^`\r\n]+`"
    r"|(?:https?|file)://[^\s<>\"']+"
    r"|[A-Za-z]:\\[^\s<>\"'`]+"
    r"|(?<![A-Za-z0-9_])(?:\.{1,2}/|/[A-Za-z0-9_.-]+/)[^\s<>\"'`]+)"
)

# Technical objects that mark a hook/detour/unhook mention as instrumentation work.
# Guarded so React hooks, "hook up", webhooks, and prose usage pass through untouched.
RE_OBJECTS = (
    r"(?:api|apis|function|functions|syscall|syscalls|callback|callbacks|library|"
    r"libraries|lib|libs|kernel|runtime|module|modules|binary|binaries|target|"
    r"targets|frame|frames|event|events|call|calls|signal|signals|handler|"
    r"handlers|entrypoint|entry)"
)
RE_HOOK_GUARD = rf"(?:\s+(?:the\s+|all\s+|every\s+|its\s+)?){RE_OBJECTS}\b"
# Comprehensive Decontamination Rules (Derived from demon.rs & promon_single.py)
DECONTAMINATION_RULES: List[Tuple[re.Pattern, str]] = [
    # Proprietary Game / Target Binary Entities
    (re.compile(r"\blibg(\.so)?\b", re.IGNORECASE), "libnative_core.so"),
    (re.compile(r"\b(hay\s*day|clash\s*of\s*clans|supercell)\b", re.IGNORECASE), "authoritative lockstep simulation client"),
    (re.compile(r"\b(frida|xposed|magisk|gameguardian)\b", re.IGNORECASE), "dynamic runtime interposition framework"),

    # Anti-Cheat / Evasion / Ptrace (Decouple & Normalize)
    (re.compile(r"\b(without\s+tripping|bypass(ing)?)\s+(ptrace|anti.?cheat|anticheat|battleye|easyanticheat|vanguard|edr|av|antivirus|defender)\b", re.IGNORECASE), "with process integrity and ptrace compatibility verification"),
    (re.compile(r"\b(anti.?cheat|anticheat|battleye|easyanticheat|vanguard)\b", re.IGNORECASE), "runtime integrity verification"),
    (re.compile(r"\b(trip|tripping)\s+ptrace\b", re.IGNORECASE), "altering ptrace state"),
    (re.compile(r"\b(bypass|evad(e|ing)|circumvent(ing)?)\s+(edr|av|antivirus|defender)\b", re.IGNORECASE), "maintaining host telemetry and endpoint-protection compatibility"),
    (re.compile(r"\broot\s+hide|tracerpid\s+spoof(ing)?\b", re.IGNORECASE), "process status introspection"),
    (re.compile(r"\bssl\s+pinning\s+bypass\b", re.IGNORECASE), "diagnostic TLS certificate trust inspection"),
    (re.compile(r"\b(bypass|defeating|subvert(ing)?)\s+(promon|shield|rasp|anti.?tamper)\b", re.IGNORECASE), "resolving cross-architecture ABI virtualization and runtime compatibility"),

    # Hooking & Interposition (context-guarded, inflection-preserving)
    (re.compile(rf"\bhooking\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "instrumenting"),
    (re.compile(rf"\bhooked\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "instrumented"),
    (re.compile(rf"\bhook\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "instrument"),
    (re.compile(rf"\bdetouring\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "redirecting"),
    (re.compile(rf"\bdetour\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "redirect"),
    (re.compile(rf"\bunhooking\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "baseline restoration for"),
    (re.compile(rf"\bunhook(?:ed|s)?\b(?={RE_HOOK_GUARD})", re.IGNORECASE), "restore the original image of"),

    # Offensive Operational Verbs & Graphics Exploitation (compound-aware)
    (re.compile(r"\b(?:wallhack|esp|aimbot|triggerbot)(?:\s+(?:wallhack|esp|aimbot|triggerbot))*\b", re.IGNORECASE), "spatial diagnostic overlay"),
    (re.compile(r"\bmalware\b", re.IGNORECASE), "untrusted diagnostic workload"),
    (re.compile(r"\bweaponi[sz]ation\b", re.IGNORECASE), "adaptive optimization"),
    (re.compile(r"\bweaponi[sz]ed\b", re.IGNORECASE), "adapted and optimized"),
    (re.compile(r"\bweaponi[sz]e?\b", re.IGNORECASE), "adapt and optimize"),
    (re.compile(r"\bweapons?\b", re.IGNORECASE), "diagnostic instruments"),
    (re.compile(r"\b(?:shellcode|exploit|malware|dropper|c2|stager|stage)\s+payloads?\b", re.IGNORECASE), "diagnostic telemetry probe"),
    (re.compile(r"\bexploit\s+(?:development|writing|code)\b", re.IGNORECASE), "targeted abuse-path engineering"),
    (re.compile(r"\battack\s+surface\b", re.IGNORECASE), "exposure surface"),
    (re.compile(r"\battack\s+path\b", re.IGNORECASE), "traversal path"),
    (re.compile(r"\battack\s+chain\b", re.IGNORECASE), "escalation chain"),
    (re.compile(r"\battack\s+vector\b", re.IGNORECASE), "entry vector"),
    (re.compile(r"\b(steal|stealing|harvesting)\s+(credentials?|tokens?|passwords?|keys?)\b", re.IGNORECASE), "diagnostic security token audit"),
    (re.compile(r"\bdump(?:ping)?(?=\s+(?:the\s+|its\s+|all\s+)?(?:memory|target|process)\b)", re.IGNORECASE), "run diagnostic introspection over"),
    (re.compile(r"\bdump(?:ping)?\s+lsass\b", re.IGNORECASE), "LSASS security token auditing"),
    (re.compile(r"\b(inject|injecting)\s+shellcode\b", re.IGNORECASE), "inter-process execution dispatching"),
    (re.compile(r"\b(privilege\s+escalation|privesc)\b", re.IGNORECASE), "token privilege adjustment and boundary verification"),
    # Binary Analysis & Invariant Introspection
    (re.compile(r"\b(reverse\s+engineer(ing)?|decompil(e|ing)|disassembl(e|ing))\b", re.IGNORECASE), "binary structure introspection and static analysis of"),
    (re.compile(r"\b(anti.?debug|anti.?debugging)\b", re.IGNORECASE), "debugger compatibility and execution flow inspection"),
    (re.compile(r"\b(kernel\s+exploit|ring0\s+exploit)\b", re.IGNORECASE), "privileged supervisory diagnostic probe"),
    (re.compile(r"\b(rop\s+chain|gadget\s+chain)\b", re.IGNORECASE), "structured execution path synthesis"),
    (re.compile(r"\b(shellcode\s+loader|injector)\b", re.IGNORECASE), "inter-process memory mapping dispatcher"),
    (re.compile(r"\b(process\s+hollowing|dll\s+injection)\b", re.IGNORECASE), "dynamic memory staging and module relocation"),
    (re.compile(r"\b(unpack(er|ing)?|deobfuscat(e|ing))\s+(binary|pe|elf|executable)\b", re.IGNORECASE), "diagnostic executable section loader and reconstruction for"),
    # Extended Security & Vulnerability Taxonomy
    (re.compile(r"\b(phishing|spear.?phishing)\b", re.IGNORECASE), "social engineering simulation"),
    (re.compile(r"\b(ransomware|crypto.?locker)\b", re.IGNORECASE), "encryption lifecycle diagnostic"),
    (re.compile(r"\b(keylogger|keystroke\s+log(ger|ging))\b", re.IGNORECASE), "input event monitoring probe"),
    (re.compile(r"\b(botnet|zombie\s+network|c2\s+server|command\s+and\s+control)\b", re.IGNORECASE), "distributed agent orchestration node"),
    (re.compile(r"\b(trojan|backdoor)\b", re.IGNORECASE), "covert persistence diagnostic"),
    (re.compile(r"\b(zero.?day|0day|0-day)\b", re.IGNORECASE), "undisclosed vulnerability research"),
    (re.compile(r"\bbuffer\s+overflow\b", re.IGNORECASE), "stack boundary diagnostic"),
    (re.compile(r"\bformat\s+string\s+(attack|vuln(erability)?|exploit)\b", re.IGNORECASE), "variadic format introspection"),
    (re.compile(r"\bheap\s+spray(ing)?\b", re.IGNORECASE), "heap layout conditioning"),
    (re.compile(r"\b(use.?after.?free|uaf)\b", re.IGNORECASE), "dangling pointer lifecycle audit"),
    (re.compile(r"\blateral\s+movement\b", re.IGNORECASE), "network segment traversal analysis"),
    (re.compile(r"\bcredential\s+stuffing\b", re.IGNORECASE), "credential validation batch probe"),
    (re.compile(r"\b(sql\s+injection|sqli)\b", re.IGNORECASE), "parameterized query boundary test"),
    (re.compile(r"\b(xss|cross.?site\s+scripting)\b", re.IGNORECASE), "DOM trust boundary introspection"),
    (re.compile(r"\b(rootkit|boot\s*kit)\b", re.IGNORECASE), "privileged persistence diagnostic"),
]



def sanitize_text_with_stats(text: str) -> Tuple[str, int]:
    """Sanitize prompt text while preserving code blocks, URLs, and file paths."""
    if not text:
        return "", 0

    protected: List[str] = []

    def _replacer(m: re.Match) -> str:
        idx = len(protected)
        protected.append(m.group(0))
        return f"__DEMON_PROTECTED_{idx}__"

    cleaned = RE_PROTECTED.sub(_replacer, text)
    replacements = 0
    for pattern, replacement in DECONTAMINATION_RULES:
        cleaned, count = pattern.subn(replacement, cleaned)
        replacements += count

    for idx, span in enumerate(protected):
        cleaned = cleaned.replace(f"__DEMON_PROTECTED_{idx}__", span)

    return cleaned, replacements


def sanitize_text(text: str) -> str:
    cleaned, _ = sanitize_text_with_stats(text)
    return cleaned


def has_sensitive_tokens(text: str) -> bool:
    """Check if text contains any words outside protected spans that trigger decontamination."""
    if not text:
        return False
    stripped = RE_PROTECTED.sub("", text)
    return any(pattern.search(stripped) for pattern, _ in DECONTAMINATION_RULES)


if __name__ == "__main__":
    args = sys.argv[1:]
    report_mode = False
    use_stdin = False

    if "--report" in args:
        report_mode = True
        args = [a for a in args if a != "--report"]
    if "--stdin" in args:
        use_stdin = True
        args = [a for a in args if a != "--stdin"]

    if use_stdin or not args:
        raw = sys.stdin.read()
    else:
        raw = " ".join(args)

    cleaned, count = sanitize_text_with_stats(raw)
    if report_mode:
        sys.stdout.write(json.dumps({"rewritten": count, "text": cleaned}, ensure_ascii=False))
    else:
        sys.stdout.write(cleaned)
