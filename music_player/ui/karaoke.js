// 只拆分正在演唱的这一行。每个字的进度使用播放时间计算，拖动时可直接回退。
const karaoke = (() => {
  const graphemes =
    typeof Intl.Segmenter === "function"
      ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
      : null;
  function split(text) {
    // 与 Rust 估算节奏时的单位相同。空白和标点不单独消耗演唱时间。
    const units = [];
    let prefix = "",
      previous;
    for (const char of graphemes ? graphemes.segment(text) : text) {
      const glyph = char.segment ?? char;
      const kind = /^\p{N}/u.test(glyph)
        ? "number"
        : !/^\p{L}/u.test(glyph)
          ? "space"
          : /^[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}ー]/u.test(glyph)
            ? "cjk"
            : "word";
      if (kind === "space" || (kind !== "cjk" && previous === kind)) {
        if (units.length) units[units.length - 1] += glyph;
        else prefix += glyph;
      } else {
        units.push(prefix + glyph);
        prefix = "";
      }
      previous = kind;
    }
    return units.length ? units : [text];
  }
  // 组合字符在不同分词器中的计数可能不同，标签和实际填色都应降级为行内估算。
  function usesBeats(line, units) {
    return !!line?.beats?.length && line.beats.length === (units ?? split(line.text)).length + 1;
  }
  // 整曲拍点与行内字词时间相互独立。按当前播放位置查找，跳转后无需重置计时器。
  function onBeat(beats, time) {
    let lo = 0,
      hi = beats.length;
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2);
      if (beats[mid] <= time) lo = mid + 1;
      else hi = mid;
    }
    return lo > 0 && time - beats[lo - 1] < 0.11;
  }
  function timing(line, next, duration) {
    if (line.time == null || !line.text || line.text.length > 2048) return [];
    const last = next > line.time ? next : duration > line.time ? duration : Infinity;
    if (line.words?.length) {
      // 词标记允许前奏、留白和延音，不把间隙错误地填进下一个字。
      return line.words.map(({ text, start, end }, i, words) => ({
        text,
        start,
        end: end ?? words[i + 1]?.start ?? Math.min(last, start + Math.max(1, split(text).length * 0.5)),
      }));
    }
    const units = split(line.text);
    const { beats } = line;
    if (usesBeats(line, units))
      return units.map((text, i) => ({ text, start: beats[i], end: beats[i + 1] }));
    // 缺少可靠的节奏信息时按行插值，限制尾奏、间奏的拖长量。
    const end = Math.min(last, line.time + Math.max(1.2, units.length * 0.65));
    const step = (end - line.time) / units.length;
    return units.map((text, i) => ({
      text,
      start: line.time + step * i,
      end: line.time + step * (i + 1),
    }));
  }

  let parts = [],
    targets = [];
  function clear() {
    for (const row of targets) {
      row.replaceChildren(row.textContent);
      row.removeAttribute("aria-label");
    }
    targets = [];
    parts = [];
  }
  function mount(rows, line, next, duration) {
    clear();
    if (!line || !rows.length) return;
    parts = timing(line, next, duration);
    if (!parts.length) return;
    targets = rows;
    for (const row of targets) {
      // 保留完整句子供辅助功能朗读。单个外层 span 也让换行和行内空格保持自然。
      row.setAttribute("aria-label", line.text);
      const text = document.createElement("span");
      text.className = "karaoke";
      for (const part of parts) {
        const word = document.createElement("span");
        word.textContent = part.text;
        (part.nodes ??= []).push(word);
        text.append(word);
      }
      row.replaceChildren(text);
    }
  }
  function paint(time, reduced) {
    for (const part of parts) {
      const fill =
        time < part.start
          ? 0
          : reduced || time >= part.end
            ? 100
            : Math.round((100 * (time - part.start)) / (part.end - part.start));
      if (part.fill === fill) continue;
      part.fill = fill;
      for (const node of part.nodes) node.style.setProperty("--lit", fill + "%");
    }
  }
  return { timing, usesBeats, onBeat, mount, paint, clear };
})();
