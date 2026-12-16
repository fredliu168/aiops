"use strict";

const pty = document.getElementById("pty");
const term = new Terminal({
    cursorBlink: true,
    fontFamily: "Menlo, ui-monospace, monospace",
    fontSize: 15,
    scrollback: 4000,
    theme: {
        background: "#1e1e1e", foreground: "#d8dee9",
        cursor: "#d8dee9", cursorAccent: "#1e1e1e",
        selectionBackground: "#28558a"
    }
});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);
term.open(pty);
pty.addEventListener("click", () => term.focus());
term.onData(input => window.webkit.messageHandlers.terminal.postMessage({input}));

function fitTerminal() {
    if (pty.clientWidth <= 0 || pty.clientHeight <= 0) return;
    fit.fit();
    window.webkit.messageHandlers.terminal.postMessage({columns: term.cols, rows: term.rows});
}
new ResizeObserver(fitTerminal).observe(pty);

// Resolve only once xterm has consumed this packet, providing backpressure on fast output.
function writeBytes(encoded) {
    const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
    return new Promise(resolve => term.write(bytes, () => resolve(true)));
}

function selectedText() {
    if (term.hasSelection()) return term.getSelection();
    const buffer = term.buffer.active;
    const lines = [];
    for (let i = 0; i < term.rows; i++) {
        lines.push(buffer.getLine(buffer.viewportY + i)?.translateToString(true) || "");
    }
    return lines.join("\n").trimEnd();
}
