// Editor entry for wBlock's CodeMirror host. Re-bundled to:
//  - pick the language from `language` (JavaScript, CSS, or filter rules)
//  - keep syntax highlighting on for typical userscripts instead of disabling
//    it whenever a single line exceeds 8192 chars; only drop it for genuinely
//    large documents, and fall back to a stream highlighter rather than none.
import { EditorState, EditorSelection, Compartment, Transaction } from "@codemirror/state";
import {
  EditorView,
  ViewPlugin,
  Decoration,
  keymap,
  drawSelection,
  gutters,
  lineNumbers,
  highlightActiveLine,
  highlightActiveLineGutter,
  highlightSpecialChars,
  dropCursor,
  rectangularSelection,
  crosshairCursor,
} from "@codemirror/view";
import {
  defaultKeymap,
  history,
  historyKeymap,
  undo,
  redo,
  undoDepth,
  redoDepth,
} from "@codemirror/commands";
import {
  searchKeymap,
  openSearchPanel,
  searchPanelOpen,
  search,
  getSearchQuery,
  highlightSelectionMatches,
} from "@codemirror/search";
import {
  indentOnInput,
  bracketMatching,
  foldGutter,
  foldKeymap,
  syntaxHighlighting,
  HighlightStyle,
} from "@codemirror/language";
import { tags } from "@lezer/highlight";
import { autocompletion, completionKeymap, closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { javascript } from "@codemirror/lang-javascript";
import { css } from "@codemirror/lang-css";

const HANDLER = "codeMirror";

// Mirrors CodeMirrorDocumentAnalysis on the Swift side.
function analyze(text) {
  let longest = 0;
  let len = 0;
  let cur = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 10 || code === 13) {
      if (cur > longest) longest = cur;
      cur = 0;
      if (code === 13 && text.charCodeAt(i + 1) === 10) i += 1;
    } else {
      cur += 1;
    }
    len += 1;
  }
  if (cur > longest) longest = cur;
  // Only disable highlighting for truly huge documents; the old 8192-char
  // long-line cutoff killed coloring for most minified userscripts.
  const isLargeDocument = text.length >= 512_000;
  return {
    isLargeDocument,
    hasLongLine: longest >= 8192,
    longestLine: longest,
  };
}

function theme() {
  return EditorView.theme({
    "&": { height: "100%", backgroundColor: "var(--cm-background)", color: "var(--cm-foreground)", fontSize: "13px" },
    ".cm-scroller": { overflow: "auto", fontFamily: "ui-monospace, SFMono-Regular, SF Mono, Menlo, Monaco, Consolas, monospace", lineHeight: "1.5" },
    ".cm-content": { padding: "12px", minHeight: "100%", caretColor: "var(--cm-caret)" },
    ".cm-cursor, .cm-dropCursor": { borderLeftColor: "var(--cm-caret)" },
    ".cm-selectionBackground": { backgroundColor: "var(--cm-selection)" },
    // Line numbers select their line on tap; they aren't text to select (#975).
    ".cm-gutters": { backgroundColor: "var(--cm-gutter-background)", color: "var(--cm-gutter-foreground)", border: "none", paddingRight: "8px", userSelect: "none", WebkitUserSelect: "none", cursor: "default" },
    "&.cm-scrolled-x .cm-gutters": { backgroundColor: "var(--cm-gutter-scrolled-background)", boxShadow: "inset -0.5px 0 0 var(--cm-border)" },
    ".cm-activeLine": { backgroundColor: "var(--cm-active-line)" },
    ".cm-activeLineGutter": { backgroundColor: "var(--cm-active-line)" },
    ".cm-search": { backgroundColor: "var(--cm-panel-background)", borderBottom: "1px solid var(--cm-border)", padding: "8px 12px", color: "var(--cm-foreground)" },
    ".cm-search input": { backgroundColor: "var(--cm-input-background)", color: "var(--cm-foreground)", border: "1px solid var(--cm-border)", borderRadius: "8px", padding: "6px 8px" },
    ".cm-search button": { backgroundColor: "var(--cm-button-background)", color: "var(--cm-foreground)", border: "1px solid var(--cm-border)", borderRadius: "8px", padding: "6px 10px" },
    ".cm-search button:hover": { backgroundColor: "var(--cm-button-hover)" },
    ".cm-wblock-match-count": { color: "var(--cm-gutter-foreground)", fontVariantNumeric: "tabular-nums", whiteSpace: "nowrap" },
    ".cm-panels": { backgroundColor: "var(--cm-panel-background)", color: "var(--cm-foreground)" },
    ".cm-matchingBracket": { backgroundColor: "var(--cm-bracket-match)", outline: "1px solid var(--cm-border)" },
    ".cm-searchMatch": { backgroundColor: "var(--cm-search-match)" },
    ".cm-searchMatch.cm-searchMatch-selected": { backgroundColor: "var(--cm-search-match-selected)" },
    ".cm-selectionMatch": { backgroundColor: "var(--cm-selection-match)" },
  });
}

// Adaptive syntax palette driven by CSS variables in codemirror.html so light
// and dark appearances both keep readable contrast (#1279).
const wblockHighlightStyle = HighlightStyle.define([
  { tag: tags.meta, color: "var(--cm-syntax-meta)" },
  { tag: tags.link, textDecoration: "underline" },
  { tag: tags.heading, textDecoration: "underline", fontWeight: "bold" },
  { tag: tags.emphasis, fontStyle: "italic" },
  { tag: tags.strong, fontWeight: "bold" },
  { tag: tags.strikethrough, textDecoration: "line-through" },
  { tag: tags.keyword, color: "var(--cm-syntax-keyword)" },
  { tag: [tags.atom, tags.bool, tags.url, tags.contentSeparator, tags.labelName], color: "var(--cm-syntax-atom)" },
  { tag: [tags.literal, tags.inserted], color: "var(--cm-syntax-literal)" },
  { tag: [tags.string, tags.deleted], color: "var(--cm-syntax-string)" },
  { tag: [tags.regexp, tags.escape, tags.special(tags.string)], color: "var(--cm-syntax-regexp)" },
  { tag: tags.definition(tags.variableName), color: "var(--cm-syntax-definition)" },
  { tag: tags.local(tags.variableName), color: "var(--cm-syntax-local)" },
  { tag: [tags.typeName, tags.namespace], color: "var(--cm-syntax-type)" },
  { tag: tags.className, color: "var(--cm-syntax-class)" },
  { tag: [tags.special(tags.variableName), tags.macroName], color: "var(--cm-syntax-special)" },
  { tag: [tags.definition(tags.propertyName), tags.propertyName], color: "var(--cm-syntax-property)" },
  { tag: tags.comment, color: "var(--cm-syntax-comment)" },
  { tag: tags.invalid, color: "var(--cm-syntax-invalid)" },
]);

const editableCompartment = new Compartment();
const readOnlyCompartment = new Compartment();
const lineWrappingCompartment = new Compartment();
const lineKindsCompartment = new Compartment();
const languageCompartment = new Compartment();
const phrasesCompartment = new Compartment();

let baselineText = "";
let dirtyKnown = false;
let suppressDirty = false;
let view = null;
let lastHistory = "";

// Undo and Redo gray out when there is nothing to step through (#932).
function postHistory(state) {
  const canUndo = !state.readOnly && undoDepth(state) > 0;
  const canRedo = !state.readOnly && redoDepth(state) > 0;
  const key = `${canUndo}${canRedo}`;
  if (key === lastHistory) return;
  lastHistory = key;
  post({ type: "historyChanged", canUndo, canRedo });
}

function post(message) {
  window.webkit?.messageHandlers?.[HANDLER]?.postMessage(message);
}

// Full-parse highlighting (Lezer tree → tags). Used for normal documents.
function fullHighlight(language) {
  return [
    language,
    bracketMatching(),
    foldGutter(),
    autocompletion(),
    closeBrackets(),
    indentOnInput(),
    syntaxHighlighting(wblockHighlightStyle, { fallback: true }),
    highlightActiveLine(),
    highlightActiveLineGutter(),
    highlightSpecialChars(),
    highlightSelectionMatches(),
  ];
}

// Lightweight stream highlighter for large documents where building a full
// parse tree is too expensive. Still gives colors, no folding/autocomplete.
function streamHighlight(language) {
  return [
    language,
    bracketMatching(),
    syntaxHighlighting(wblockHighlightStyle, { fallback: true }),
    highlightActiveLine(),
    highlightActiveLineGutter(),
    highlightSpecialChars(),
    highlightSelectionMatches(),
  ];
}

// iOS keeps drawing its own selection beside CodeMirror's drawn one, and the
// two drift apart (#975). Touch devices use the native selection alone.
const isTouch = navigator.maxTouchPoints > 0;

function isWholeLine(state, range) {
  if (range.empty) return false;
  const line = state.doc.lineAt(range.from);
  return range.from === line.from && range.to === line.to;
}

// Clicking a line number selects that line. Further clicks add lines while
// only whole lines are selected; a double click keeps just the one line. The
// native iOS selection is a single range, so there a click extends it instead.
function selectLine(view, line, event) {
  const { state } = view;
  const range = EditorSelection.range(line.from, line.to);
  const ranges = state.selection.ranges;
  const extending = event.detail < 2 && line.from < line.to && ranges.every((r) => isWholeLine(state, r));
  let selection;
  if (!extending) {
    selection = EditorSelection.create([range]);
  } else if (isTouch) {
    const from = Math.min(ranges[0].from, line.from);
    const to = Math.max(ranges[ranges.length - 1].to, line.to);
    selection = EditorSelection.create([EditorSelection.range(from, to)]);
  } else {
    const kept = ranges.filter((r) => r.from !== line.from);
    selection = kept.length === ranges.length
      ? EditorSelection.create([...ranges, range], ranges.length)
      : kept.length ? EditorSelection.create(kept, kept.length - 1) : EditorSelection.single(line.from);
  }
  view.dispatch({ selection, userEvent: "select.pointer" });
  view.focus();
  return true;
}

function baseExtensions() {
  return [
    history(),
    // Keep line numbers pinned on horizontal scroll; stickyGutterBackdrop gives
    // the gutter an opaque surface once scrolled so code never bleeds through.
    gutters({ fixed: true }),
    stickyGutterBackdrop,
    lineNumbers({ domEventHandlers: { mousedown: selectLine } }),
    isTouch ? [] : drawSelection(),
    highlightActiveLine(),
    highlightActiveLineGutter(),
    highlightSpecialChars(),
    dropCursor(),
    rectangularSelection(),
    crosshairCursor(),
    EditorState.allowMultipleSelections.of(true),
    EditorView.contentAttributes.of({
      spellcheck: "false",
      autocorrect: "off",
      autocapitalize: "off",
      autocomplete: "off",
    }),
    keymap.of([
      ...closeBracketsKeymap,
      ...defaultKeymap,
      ...searchKeymap,
      ...historyKeymap,
      ...foldKeymap,
      ...completionKeymap,
    ]),
    search({ top: true }),
    matchCounter,
    // The search panel's fields are built without the editor's content
    // attributes, so autocorrect rewrote search terms (#943).
    EditorView.updateListener.of((update) => {
      if (!searchPanelOpen(update.state) || searchPanelOpen(update.startState)) return;
      for (const field of update.view.dom.querySelectorAll(".cm-search .cm-textfield")) {
        field.setAttribute("autocorrect", "off");
        field.setAttribute("autocapitalize", "off");
        field.setAttribute("spellcheck", "false");
      }
    }),
    theme(),
    EditorView.updateListener.of((update) => {
      if (update.transactions.length) postHistory(update.state);
      if (!update.docChanged || suppressDirty) return;
      post({ type: "documentChanged" });
      if (!dirtyKnown) {
        dirtyKnown = true;
        post({ type: "dirtyStateChanged", isDirty: true });
        return;
      }
      if (update.state.doc.length !== baselineText.length) return;
      const nowDirty = update.state.doc.toString() !== baselineText;
      if (nowDirty !== dirtyKnown) {
        dirtyKnown = nowDirty;
        post({ type: "dirtyStateChanged", isDirty: nowDirty });
      }
    }),
  ];
}

// Keep the gutter transparent at rest so the sheet's own surface shows through
// cleanly, then apply an opaque surface and hairline once scrolled horizontally
// so scrolled lines never overlap the sticky line numbers.
const stickyGutterBackdrop = ViewPlugin.fromClass(class {
  constructor(editorView) {
    this.view = editorView;
    this.scrolled = false;
    this.onScroll = () => this.sync();
    editorView.scrollDOM.addEventListener("scroll", this.onScroll, { passive: true });
    this.sync();
  }
  update(update) {
    if (update.geometryChanged || update.docChanged) this.sync();
  }
  sync() {
    const next = this.view.scrollDOM.scrollLeft > 0.5;
    if (next === this.scrolled) return;
    this.scrolled = next;
    this.view.dom.classList.toggle("cm-scrolled-x", next);
  }
  destroy() {
    this.view.scrollDOM.removeEventListener("scroll", this.onScroll);
    this.view.dom.classList.remove("cm-scrolled-x");
  }
});

// "3 of 120" beside the Find field (#1100). The count is kept per query and
// document; moving between matches only looks up the selected one.
const matchCounter = ViewPlugin.fromClass(class {
  constructor(editorView) {
    this.query = null;
    this.doc = null;
    this.starts = [];
    this.sync(editorView);
  }
  update(update) {
    if (searchPanelOpen(update.state)) this.sync(update.view);
  }
  sync(editorView) {
    const field = editorView.dom.querySelector(".cm-search .cm-textfield[name=search]");
    if (!field) return;
    let label = field.nextElementSibling;
    if (!label?.classList.contains("cm-wblock-match-count")) {
      label = document.createElement("span");
      label.className = "cm-wblock-match-count";
      field.after(label);
      // Previous and next wrap as one unit, so they never split across rows.
      const next = editorView.dom.querySelector(".cm-search button[name=next]");
      const prev = editorView.dom.querySelector(".cm-search button[name=prev]");
      const pair = document.createElement("span");
      pair.className = "cm-wblock-nav";
      next.before(pair);
      pair.append(next, prev);
    }
    const { state } = editorView;
    const query = getSearchQuery(state);
    if (query !== this.query || state.doc !== this.doc) {
      this.query = query;
      this.doc = state.doc;
      this.starts = [];
      if (query.valid) {
        const cursor = query.getCursor(state);
        for (let next = cursor.next(); !next.done; next = cursor.next()) this.starts.push(next.value.from);
      }
    }
    if (!query.valid) {
      label.textContent = "";
      return;
    }
    const { from } = state.selection.main;
    let low = 0;
    let high = this.starts.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (this.starts[mid] < from) low = mid + 1; else high = mid;
    }
    const current = this.starts[low] === from && !state.selection.main.empty ? low + 1 : 0;
    label.textContent = state.phrase("$1 of $2", current.toLocaleString(), this.starts.length.toLocaleString());
  }
});

function highlightBlock(analysis, name) {
  // Filter rules have no grammar here; their rule type colors the line.
  if (name === "filterRules") return [];
  const language = name === "css" ? css() : javascript();
  if (analysis.isLargeDocument) {
    return streamHighlight(language);
  }
  return fullHighlight(language);
}

// FilterRuleKind raw values on the Swift side.
const RULE_KINDS = new Set(["comment", "network", "elementHiding", "advanced", "removeParam", "unsupported", "duplicate"]);

function visibleRuleDecorations(editorView, lineKinds) {
  const ranges = [];
  const seen = new Set();
  for (const visible of editorView.visibleRanges) {
    let line = editorView.state.doc.lineAt(visible.from);
    const lastLine = editorView.state.doc.lineAt(visible.to);
    while (line.number <= lastLine.number) {
      const kind = lineKinds[String(line.number - 1)];
      if (kind && RULE_KINDS.has(kind) && !seen.has(line.number)) {
        ranges.push(Decoration.line({
          attributes: { class: `wblock-rule-${kind}` },
        }).range(line.from));
        seen.add(line.number);
      }
      if (line.number === lastLine.number) break;
      line = editorView.state.doc.line(line.number + 1);
    }
  }
  return Decoration.set(ranges, true);
}

function categoryDecorations(lineKinds) {
  if (!lineKinds || Object.keys(lineKinds).length === 0) return [];
  return ViewPlugin.fromClass(class {
    constructor(editorView) {
      this.decorations = visibleRuleDecorations(editorView, lineKinds);
    }
    // Edits move the colors with their lines until Swift sends new kinds.
    update(update) {
      if (update.docChanged) {
        this.decorations = this.decorations.map(update.changes);
      } else if (update.viewportChanged) {
        this.decorations = visibleRuleDecorations(update.view, lineKinds);
      }
    }
  }, { decorations: (plugin) => plugin.decorations });
}

function reconfigure(compartment, extension) {
  if (view) view.dispatch({ effects: compartment.reconfigure(extension) });
}

window.wblockEditor = {
  boot(config) {
    const text = config.text ?? "";
    const analysis = analyze(text);
    const lineWrapping = !!config.lineWrapping;
    const editable = !!config.editable;
    const phrases = config.phrases ?? {};
    const language = config.language ?? "javascript";
    const lineKinds = config.lineKinds ?? {};
    baselineText = text;
    dirtyKnown = false;

    const extensions = [
      ...baseExtensions(),
      editableCompartment.of(EditorView.editable.of(editable)),
      readOnlyCompartment.of(EditorState.readOnly.of(!editable)),
      lineWrappingCompartment.of(lineWrapping ? EditorView.lineWrapping : []),
      lineKindsCompartment.of(categoryDecorations(lineKinds)),
      languageCompartment.of(highlightBlock(analysis, language)),
      phrasesCompartment.of(EditorState.phrases.of(phrases)),
    ];

    const state = EditorState.create({ doc: text, extensions });
    const parent = document.getElementById("editor");
    view?.destroy();
    view = new EditorView({ state, parent });
    lastHistory = "";
    postHistory(view.state);
    post({
      type: "ready",
      analysis: {
        ...analysis,
        lineWrapping,
        syntaxHighlightingEnabled: !analysis.isLargeDocument,
      },
    });
    post({ type: "dirtyStateChanged", isDirty: false });
  },
  setEditable(editable) {
    reconfigure(editableCompartment, EditorView.editable.of(!!editable));
    reconfigure(readOnlyCompartment, EditorState.readOnly.of(!editable));
    if (view) postHistory(view.state);
    if (editable) view?.focus();
  },
  setLineWrapping(enabled) {
    reconfigure(lineWrappingCompartment, enabled ? EditorView.lineWrapping : []);
    document.body.classList.toggle("cm-wrap-lines", !!enabled);
    if (enabled && view) {
      view.scrollDOM.scrollLeft = 0;
      view.dom.classList.remove("cm-scrolled-x");
    }
  },
  setDocument(text, markClean = false, lineKinds = {}) {
    if (!view) return;
    const nextText = text ?? "";
    suppressDirty = true;
    view.dispatch({
      changes: { from: 0, to: view.state.doc.length, insert: nextText },
      effects: lineKindsCompartment.reconfigure(categoryDecorations(lineKinds)),
      // Loading a document is not an edit the user can undo back out of.
      annotations: markClean ? Transaction.addToHistory.of(false) : [],
    });
    suppressDirty = false;
    if (markClean) {
      baselineText = nextText;
      dirtyKnown = false;
      post({ type: "dirtyStateChanged", isDirty: false });
    }
  },
  setLineKinds(lineKinds) {
    reconfigure(lineKindsCompartment, categoryDecorations(lineKinds));
  },
  getDocument() {
    return view ? view.state.doc.toString() : "";
  },
  undo() {
    return view && !view.state.readOnly ? undo(view) : false;
  },
  redo() {
    return view && !view.state.readOnly ? redo(view) : false;
  },
  openSearch() {
    if (!view) return false;
    return openSearchPanel(view);
  },
  focus() {
    view?.focus();
  },
};
