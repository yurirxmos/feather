// The prompt panel, mirroring `PromptView` in the macOS app. It renders `PanelState` from Rust and
// sends intents back; captured content never lives here beyond the selection preview.

import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { h, featherIcon, returnKeyIcon, rowIcon } from "./dom";
import { t } from "./i18n";

type ContextOptions = {
  includeApp: boolean;
  includeFocusedText: boolean;
  includeSelection: boolean;
  includeWindowText: boolean;
  includeWindow: boolean;
};

type DebugDetail =
  | { kind: "characters"; count: number; cut: boolean; partial: boolean }
  | { kind: "image"; bytes: number; width: number | null; height: number | null }
  | { kind: "notReady" };

type DebugField = {
  kind: "app" | "windowTitle" | "selectedText" | "focusedText" | "windowText" | "screenshot";
  state: "included" | "empty" | "off";
  detail: DebugDetail | null;
};

/** Metadata only: which provider answered, whether the image was forwarded, and what was tried. */
type DebugServer = {
  provider: string | null;
  model: string | null;
  image: string | null;
  imageBytes: number | null;
  attempts: string[];
};

/** The admin Debug section, kept in Rust's session and discarded when the panel closes. */
type DebugInfo = {
  fields: DebugField[];
  context: string;
  systemPrompt: string;
  imageBytes: number | null;
  imageWidth: number | null;
  imageHeight: number | null;
  imageLate: boolean;
  server: DebugServer | null;
  error: string | null;
  echo: { firstSimilarity: number; retrySimilarity: number | null; keptFirst: boolean } | null;
  vision: { loading: boolean; text: string; error: string | null; server: DebugServer | null };
};

type PanelState = {
  appName: string | null;
  selectedPreview: string | null;
  hasFocusedText: boolean;
  hasWindowText: boolean;
  windowTextWasTruncated: boolean;
  /** The shortcut was pressed while typing in a field, such as a message or email body. */
  focusIsInTextField: boolean;
  options: ContextOptions;
  isCapturing: boolean;
  captureStatus: "readingScreen" | "capturingWindow" | null;
  result: string;
  streamingResult: string;
  answer: string;
  streamingAnswer: string;
  isGenerating: boolean;
  generationStartedAt: number | null;
  errorMessage: string | null;
  /** Sanitized provider text under `errorMessage`; decorative for assistive tech. */
  errorDetail: string | null;
  notice: string | null;
  /** Whether `notice` reports something done, such as a copy, rather than something to review. */
  noticeIsSuccess: boolean;
  /** No provider is connected yet, so the panel only offers to open Settings. */
  needsSetup: boolean;
  /** The app Insert pastes into. */
  insertTarget: string | null;
  captureCount: number;
  hasScreenshot: boolean;
  /** How many recent conversations ↑ can bring back. */
  recentCount: number;
  focusToken: number;
  restoreInstruction: string | null;
  restoreToken: number;
  /** Set while ↑ and ↓ show a recent conversation. */
  browsing: { position: number; count: number; instruction: string } | null;
  /** The last instruction was a question on a connection that only assists typing. */
  suggestsPlus: boolean;
  /** The admin Debug section; null unless an admin turned it on. */
  debug: DebugInfo | null;
  /** Whether the panel can fetch the screenshot the debug section shows. */
  hasDebugImage: boolean;
};

/** "12s" under a minute, then "1m 5s", then "1h 2m", like `ElapsedTime` in the macOS app. */
export function elapsed(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  if (hours > 0) return `${hours}h ${minutes}m`;
  if (minutes > 0) return `${minutes}m ${total % 60}s`;
  return `${total}s`;
}

/** A piece of context the reply can be written from, which the user can leave out of this request. */
type ContextSource = { option: string; isOn: boolean; title: string; hint: string };

function contextRow(isOn: boolean, title: string, detail: string): HTMLElement {
  return h(
    "div",
    { class: isOn ? "context-row" : "context-row off" },
    h("span", { class: "context-mark", "aria-hidden": "true" }, isOn ? "✓" : "–"),
    h("div", {}, h("p", { class: "context-name" }, title), h("p", { class: "context-detail" }, detail)),
  );
}

export async function startPanel(root: HTMLElement): Promise<void> {
  document.body.classList.add("panel-body");

  const field = h("textarea", { class: "instruction", rows: "1", spellcheck: "true", "aria-label": t("What do you want to write?") });
  const icon = featherIcon();
  const content = h("div", { class: "panel-content" });
  const inputRow = h("div", { class: "input-row" }, icon, field);
  const footer = h("div", { class: "panel-footer" });
  // A floating card over the panel, like a shadcn popover: it opens after a short pause on the
  // context summary and stays open while the pointer or focus is on it or on the card itself. The
  // window already has room above the panel, so opening it never resizes the window.
  const contextCard = h("div", { class: "context-card" });
  let contextTimer: number | undefined;
  const setContextCard = (open: boolean) => {
    window.clearTimeout(contextTimer);
    contextTimer = window.setTimeout(() => {
      contextCard.dataset.open = String(open);
    }, open ? 120 : 200);
  };
  const inContext = (node: EventTarget | null) => (node instanceof Element ? node.closest(".context-summary, .context-card") : null);
  footer.addEventListener("pointerover", (event) => {
    if (inContext(event.target)) setContextCard(true);
  });
  footer.addEventListener("pointerout", (event) => {
    if (inContext(event.target) && !inContext(event.relatedTarget)) setContextCard(false);
  });
  footer.addEventListener("focusin", (event) => {
    if (inContext(event.target)) setContextCard(true);
  });
  footer.addEventListener("focusout", (event) => {
    if (inContext(event.target) && !inContext(event.relatedTarget)) setContextCard(false);
  });
  // Status changes the panel shows only visually are read out from here. It stays in the page,
  // because screen readers only announce changes to a live region that already exists.
  const announcer = h("p", { class: "sr-only", "aria-live": "polite" });
  const panel = h("section", { class: "panel", "data-tauri-drag-region": true }, content, inputRow, footer);
  root.replaceChildren(panel, announcer);

  // Drawn, wired, and sized before asking Rust for anything, so the panel stays usable and shows
  // the reason if the state cannot be loaded.
  let state: PanelState = EMPTY_STATE;
  let focusToken = -1;
  let restoreToken = state.restoreToken;
  let timer: number | undefined;
  let typingTimer: number | undefined;
  let hints = h("div", { class: "hints" });
  // The Debug section starts collapsed; the thumbnail is fetched from Rust only while it is open,
  // and kept here for the panel's lifetime only.
  let debugOpen = false;
  let systemPromptOpen = false;
  let thumbnail: { context: string; src: string } | null = null;
  let thumbnailPending: string | null = null;

  const autosize = () => {
    field.style.height = "auto";
    field.style.height = `${Math.min(field.scrollHeight, 5 * 24)}px`;
  };

  const announce = (message: string | null) => {
    if (!message) return;
    announcer.textContent = "";
    // Setting the text after a frame makes a repeated message announce again.
    window.requestAnimationFrame(() => (announcer.textContent = message));
  };

  const submit = () => {
    const instruction = field.value;
    void invoke("prompt_submit", { instruction });
    if (instruction.trim() !== "" && !state.needsSetup) {
      field.value = "";
      autosize();
      renderHints();
    }
  };

  const newConversation = () => {
    field.value = "";
    autosize();
    void invoke("prompt_new_conversation");
  };

  const hasResult = () => state.result !== "" || state.answer !== "" || state.isGenerating;
  const canInsert = () => state.result !== "" && !state.isGenerating;
  const canCopyAnswer = () => state.result === "" && state.answer !== "" && !state.isGenerating;

  /** Enter refines or generates while there is an instruction, and inserts once the field is
   * empty and a reply is ready; the hint always names what Enter will do. */
  const renderHints = () => {
    const next = h("div", { class: "hints" });
    // Ctrl+N works at any time; the hint shows once there is a conversation to leave.
    if (hasResult()) next.append(keyHint(["Ctrl N"], t("New"), false, newConversation));
    if (field.value.trim() !== "" && !state.isGenerating) {
      next.append(keyHint([returnKeyIcon()], hasResult() ? t("Refine") : t("Generate"), false, submit));
    } else if (canInsert()) {
      next.append(keyHint([returnKeyIcon()], t("Insert"), true, () => void invoke("prompt_insert")));
    } else if (canCopyAnswer()) {
      // Only an answer came back, so there is nothing to insert.
      next.append(keyHint([returnKeyIcon()], t("Copy"), true, () => void invoke("prompt_copy")));
    } else if (field.value === "" && !hasResult() && !state.browsing && state.recentCount > 0) {
      next.append(keyHint(["↑"], t("Recent"), false, () => void invoke("prompt_browse", { direction: "older" })));
    }
    if (canInsert() || canCopyAnswer()) next.append(keyHint(["Ctrl R"], t("Retry"), false, () => void invoke("prompt_regenerate")));
    hints.replaceWith(next);
    hints = next;
  };

  const renderSetup = () => {
    inputRow.hidden = true;
    content.replaceChildren(
      h("div", { class: "setup" }, featherIcon(), h("p", { class: "setup-text" }, t("Connect a provider in Settings so Feather can write for you."))),
    );
    footer.replaceChildren(
      h("div", { class: "footer-row end" }, keyHint([returnKeyIcon()], t("Open Settings"), true, () => void invoke("prompt_open_settings"))),
    );
  };

  const debugFieldLabel = (kind: DebugField["kind"]): string => {
    switch (kind) {
      case "app":
        return t("App");
      case "windowTitle":
        return t("Window title");
      case "selectedText":
        return t("Selected text");
      case "focusedText":
        return t("Focused field text");
      case "windowText":
        return t("Window text");
      case "screenshot":
        return t("Screenshot");
    }
  };

  const formatBytes = (bytes: number): string => (bytes < 1024 ? `${bytes} B` : `${Math.round(bytes / 1024)} KB`);

  const debugFieldValue = (field: DebugField, late: boolean): string => {
    if (field.state === "off") return t("Off");
    if (field.state === "empty") {
      return field.detail?.kind === "notReady" ? t("Not ready when the request was sent") : t("Empty");
    }
    const detail = field.detail;
    if (!detail) return t("Included");
    switch (detail.kind) {
      case "characters": {
        const parts = [t("{count} characters", { count: detail.count })];
        if (detail.cut) parts.push(t("cut to 8,000 characters"));
        if (detail.partial) parts.push(t("partial window"));
        return parts.join(" · ");
      }
      case "image": {
        const size = detail.width !== null && detail.height !== null ? ` · ${detail.width}×${detail.height}` : "";
        const notReady = late ? ` · ${t("Not ready when the request was sent")}` : "";
        return `${formatBytes(detail.bytes)}${size}${notReady}`;
      }
      case "notReady":
        return t("Included");
    }
  };

  const debugImageDelivery = (image: string): string => {
    if (image === "forwarded") return t("Forwarded");
    if (image === "stripped") return t("Stripped: the model can't read images");
    if (image === "none") return t("None");
    return image;
  };

  const debugServerRows = (server: DebugServer): HTMLElement => {
    const rows: HTMLElement[] = [];
    const add = (label: string, value: string) =>
      rows.push(h("p", { class: "debug-row" }, h("span", { class: "debug-label" }, label), h("span", { class: "debug-value" }, value)));
    if (server.provider !== null) add(t("Provider"), server.provider);
    if (server.model !== null) add(t("Model"), server.model);
    if (server.image !== null) add(t("Image"), debugImageDelivery(server.image));
    if (server.attempts.length > 0) add(t("Attempts"), server.attempts.join(", "));
    return h("div", {}, ...rows);
  };

  /** Fetches the sent screenshot from Rust only while the section is open; kept in memory only. */
  const loadThumbnail = (context: string) => {
    if (!state.hasDebugImage) return;
    if (thumbnail?.context === context || thumbnailPending === context) return;
    thumbnailPending = context;
    void invoke<string | null>("prompt_debug_image")
      .then((src) => {
        if (src) thumbnail = { context, src };
      })
      .finally(() => {
        if (thumbnailPending === context) thumbnailPending = null;
        render();
      });
  };

  const debugSection = (debug: DebugInfo): HTMLElement => {
    if (debugOpen) loadThumbnail(debug.context);
    const fields = h(
      "div",
      { class: "debug-fields" },
      ...debug.fields.map((field) =>
        h(
          "p",
          { class: "debug-row" },
          h("span", { class: "debug-label" }, debugFieldLabel(field.kind)),
          h("span", { class: "debug-value" }, debugFieldValue(field, debug.imageLate)),
        ),
      ),
    );
    const preview =
      thumbnail && thumbnail.context === debug.context
        ? h("img", { class: "debug-image", src: thumbnail.src, alt: t("The screenshot sent with the request") })
        : null;
    const context = h("pre", { class: "debug-context" }, debug.context);
    const systemPrompt = h(
      "details",
      {
        class: "debug-system",
        open: systemPromptOpen,
        ontoggle: (event: Event) => {
          systemPromptOpen = (event.target as HTMLDetailsElement).open;
        },
      },
      h("summary", {}, t("System prompt")),
      h("pre", { class: "debug-context" }, debug.systemPrompt),
    );
    const server = debug.server
      ? debugServerRows(debug.server)
      : h("p", { class: "caption" }, t("No debug headers: this provider doesn't report them, or this account isn't an admin."));
    const error = debug.error ? h("p", { class: "error" }, debug.error) : null;
    const echo = debug.echo
      ? h(
          "p",
          { class: "caption" },
          debug.echo.retrySimilarity === null
            ? t("The first reply repeated the other person ({first}% similar), so Feather generated it again.", { first: debug.echo.firstSimilarity })
            : t("The retry repeated the other person too ({retry}% similar), so Feather stopped instead of showing it.", { retry: debug.echo.retrySimilarity }),
        )
      : null;
    const visionButton = h(
      "button",
      { type: "button", class: "small-button", disabled: debug.vision.loading || state.isGenerating, onclick: () => void invoke("prompt_describe_image") },
      t("What does the AI see?"),
    );
    return h(
      "details",
      {
        class: "debug",
        open: debugOpen,
        ontoggle: (event: Event) => {
          debugOpen = (event.target as HTMLDetailsElement).open;
          if (debugOpen) loadThumbnail(debug.context);
        },
      },
      h("summary", {}, t("Debug")),
      h(
        "div",
        { class: "debug-body" },
        h("p", { class: "block-label" }, t("Context sent")),
        fields,
        preview,
        context,
        systemPrompt,
        h("p", { class: "block-label" }, t("Server")),
        server,
        echo,
        error,
        h("div", { class: "debug-actions" }, visionButton, debug.vision.loading ? h("span", { class: "spinner", "aria-hidden": "true" }) : null),
        debug.vision.error ? h("p", { class: "error" }, debug.vision.error) : null,
        debug.vision.text ? h("p", { class: "debug-vision" }, debug.vision.text) : null,
        debug.vision.server ? debugServerRows(debug.vision.server) : null,
      ),
    );
  };

  const render = () => {
    window.clearInterval(timer);
    // The thumbnail belongs to one debug snapshot; it is never kept when the panel has none.
    if (!state.debug) {
      thumbnail = null;
      thumbnailPending = null;
      debugOpen = false;
      systemPromptOpen = false;
    }
    panel.classList.toggle("generating", state.isGenerating);
    if (state.needsSetup) return renderSetup();
    inputRow.hidden = false;

    field.placeholder = hasResult() ? t("Refine: shorter, more formal…") : t("What do you want to write?");
    // The panel opens before the window text is read; typing waits for it.
    field.disabled = state.isGenerating || state.captureStatus === "readingScreen";

    // Once a new reply starts arriving it takes the place of the previous one, so there is only
    // ever one reply on screen, always in the same spot above the field.
    const isStreaming = state.isGenerating && (state.streamingAnswer !== "" || state.streamingResult !== "");
    const answer = isStreaming ? state.streamingAnswer : state.answer;
    const result = isStreaming ? state.streamingResult : state.result;

    const blocks: (Node | null)[] = [];
    if (state.selectedPreview) blocks.push(h("p", { class: "selection-preview" }, state.selectedPreview));
    if (state.browsing) blocks.push(browsingCaption(state.browsing));
    // Paid plans answer questions; the answer is for reading and only the suggestion is inserted.
    if (answer) blocks.push(h("p", { class: "block-label" }, t("Answer")), h("p", { class: state.isGenerating ? "answer muted" : "answer" }, answer));
    if (answer && result) blocks.push(h("p", { class: "block-label" }, t("Suggested text")));
    if (result) blocks.push(responseBlock(result, state.isGenerating));
    if (state.debug) blocks.push(debugSection(state.debug));
    content.replaceChildren(...blocks.filter((block): block is Node => block !== null));

    const below: Node[] = [];
    if (state.isGenerating) {
      const clock = h("span", { class: "elapsed", "aria-hidden": "true" });
      const tick = () => {
        clock.textContent = elapsed((Date.now() - (state.generationStartedAt ?? Date.now())) / 1000);
      };
      tick();
      timer = window.setInterval(tick, 1000);
      below.push(
        h(
          "div",
          { class: "generating-row" },
          h("span", { class: "generating-label" }, t("Generating…")),
          clock,
          h(
            "button",
            { class: "small-button", type: "button", "aria-label": t("Cancel"), onclick: () => void invoke("prompt_cancel_generation") },
            t("Cancel"),
            h("kbd", {}, "Esc"),
          ),
        ),
      );
    }
    if (state.errorMessage) {
      const warning = rowIcon("info");
      warning.classList.add("status-icon");
      below.push(h("p", { class: "error" }, warning, h("span", {}, state.errorMessage)));
      if (state.errorDetail) {
        // Provider text is untrusted plain data: h() sets it as a text node, never HTML.
        below.push(h("p", { class: "error-detail", "aria-hidden": "true" }, state.errorDetail));
      }
    }
    if (state.notice) {
      const glyph = rowIcon(state.noticeIsSuccess ? "success" : "info");
      glyph.classList.add("status-icon");
      below.push(h("p", { class: "notice" }, glyph, h("span", {}, state.notice)));
    }
    if (state.suggestsPlus && !state.isGenerating && state.result) {
      below.push(h("p", { class: "caption" }, t("To get answers to your questions while Feather writes, subscribe to Feather Plus.")));
    }

    const sources: ContextSource[] = [];
    if (state.appName) sources.push({ option: "app", isOn: state.options.includeApp, title: state.appName, hint: t("Feather knows which app you are in") });
    if (state.selectedPreview !== null) {
      sources.push({ option: "selection", isOn: state.options.includeSelection, title: t("Text selected"), hint: t("Feather sees the text you selected") });
    }
    if (state.hasWindowText) {
      // A window too large to read whole within the capture limits is read in part.
      sources.push(
        state.windowTextWasTruncated
          ? { option: "windowText", isOn: state.options.includeWindowText, title: t("Partial window"), hint: t("This window is too large to read whole, so Feather read only part of it") }
          : { option: "windowText", isOn: state.options.includeWindowText, title: t("Window"), hint: t("Feather is reading the window you are in") },
      );
    }
    if (state.hasScreenshot) {
      sources.push({ option: "window", isOn: state.options.includeWindow, title: t("Screenshot"), hint: t("Feather sends a picture of the window with your request") });
    }
    const chips = h("div", { class: "chips" });
    if (sources.length > 0) {
      const on = sources.filter((source) => source.isOn);
      const off = sources.filter((source) => !source.isOn);
      contextCard.replaceChildren(
        h("p", { class: "context-card-title" }, t("Sent with your request")),
        ...on.map((source) => contextRow(true, source.title, source.hint)),
        ...off.map((source) => contextRow(false, source.title, t("left out"))),
        ...(state.focusIsInTextField
          ? [h("p", { class: "context-card-note" }, t("Feather opened while you were typing; Insert writes the reply in that field"))]
          : []),
      );
      chips.append(
        h(
          "span",
          { class: "context-summary", tabindex: "0", "aria-label": `${t("Context")} ${on.length}/${sources.length}` },
          t("Context"),
          h("span", { class: "context-count" }, `${on.length}/${sources.length}`),
        ),
      );
    } else {
      chips.append(h("span", { class: "caption" }, t("No app context")));
    }
    below.push(contextCard);
    if (state.isCapturing) {
      chips.append(
        h(
          "span",
          { class: "capturing" },
          h("span", { class: "spinner", "aria-hidden": "true" }),
          state.captureStatus === "capturingWindow" ? t("Capturing window…") : t("Reading window…"),
        ),
      );
    }

    footer.replaceChildren(...below, h("div", { class: "footer-row" }, chips, hints));
    renderHints();
  };

  const apply = (next: PanelState) => {
    const previous = state;
    state = next;
    render();

    // Focus goes back to the field when the panel shows and once it can be typed in again, never
    // on every update, so Tab can reach the chips and hints.
    const finished = previous.isGenerating && !state.isGenerating;
    const unlocked = previous.captureStatus === "readingScreen" && state.captureStatus !== "readingScreen";
    if (state.focusToken !== focusToken || finished || unlocked) {
      focusToken = state.focusToken;
      if (!state.needsSetup) field.focus();
    }
    if (state.restoreToken !== restoreToken) {
      restoreToken = state.restoreToken;
      if (state.restoreInstruction && field.value === "") {
        field.value = state.restoreInstruction;
        autosize();
        renderHints();
      }
    }

    if (state.errorMessage && state.errorMessage !== previous.errorMessage) announce(state.errorMessage);
    else if (state.notice && state.notice !== previous.notice) announce(state.notice);
    else if (finished && (state.result || state.answer)) announce(t("Reply ready."));
  };

  field.addEventListener("input", () => {
    autosize();
    renderHints();
    icon.classList.toggle("typing", field.value !== "");
    // Each keystroke swings the feather the other way around its nib, like writing.
    icon.classList.toggle("upstroke");
    window.clearTimeout(typingTimer);
    typingTimer = window.setTimeout(() => icon.classList.remove("typing"), 420);
  });

  window.addEventListener("keydown", (event) => {
    const control = event.ctrlKey || event.metaKey;
    if (event.key === "Escape") {
      // Esc stops a running reply; otherwise it closes, and ↑ brings the conversation back.
      event.preventDefault();
      void invoke("prompt_dismiss");
    } else if (event.key === "Enter" && control && !event.shiftKey && !event.altKey) {
      event.preventDefault();
      void invoke("prompt_copy");
    } else if (event.key === "Enter" && !control && !event.shiftKey && !event.altKey) {
      // Enter on a focused hint or chip activates it instead.
      if (event.target instanceof HTMLButtonElement) return;
      event.preventDefault();
      submit();
    } else if (
      (event.key === "ArrowUp" || event.key === "ArrowDown") &&
      !control && !event.shiftKey && !event.altKey &&
      field.value === "" && !state.isGenerating && !state.needsSetup
    ) {
      // With an empty field, ↑ and ↓ move through recent conversations.
      event.preventDefault();
      void invoke("prompt_browse", { direction: event.key === "ArrowUp" ? "older" : "newer" });
    } else if (control && !event.shiftKey && !event.altKey && event.key.toLowerCase() === "n") {
      event.preventDefault();
      newConversation();
    } else if (control && !event.shiftKey && !event.altKey && event.key.toLowerCase() === "r") {
      event.preventDefault();
      void invoke("prompt_regenerate");
    }
  });

  // The window follows the panel's height, growing upward from its anchored bottom edge.
  new ResizeObserver(() => {
    void invoke("panel_resize", { height: Math.ceil(panel.getBoundingClientRect().height) });
  }).observe(panel);

  render();
  try {
    await listen<PanelState>("prompt-state", (event) => apply(event.payload));
    const initial = await invoke<PanelState>("prompt_state");
    restoreToken = initial.restoreToken;
    apply(initial);
  } catch (error) {
    apply({ ...state, errorMessage: String(error), errorDetail: null });
  }
}

const EMPTY_STATE: PanelState = {
  appName: null,
  selectedPreview: null,
  hasFocusedText: false,
  hasWindowText: false,
  windowTextWasTruncated: false,
  focusIsInTextField: false,
  options: { includeApp: true, includeFocusedText: true, includeSelection: true, includeWindowText: true, includeWindow: false },
  isCapturing: false,
  captureStatus: null,
  result: "",
  streamingResult: "",
  answer: "",
  streamingAnswer: "",
  isGenerating: false,
  generationStartedAt: null,
  errorMessage: null,
  errorDetail: null,
  notice: null,
  noticeIsSuccess: false,
  needsSetup: false,
  insertTarget: null,
  captureCount: 0,
  hasScreenshot: false,
  recentCount: 0,
  focusToken: 0,
  restoreInstruction: null,
  restoreToken: 0,
  browsing: null,
  suggestsPlus: false,
  debug: null,
  hasDebugImage: false,
};

function browsingCaption(browsing: NonNullable<PanelState["browsing"]>): HTMLElement {
  return h(
    "div",
    { class: "browsing" },
    h(
      "p",
      { class: "browsing-title" },
      h("span", {}, `↺ ${t("Previous conversation {current} of {total}", { current: browsing.position, total: browsing.count })}`),
      h("kbd", {}, "↑ ↓"),
    ),
    browsing.instruction ? h("p", { class: "browsing-instruction" }, browsing.instruction) : null,
  );
}

function responseBlock(text: string, muted: boolean): HTMLElement {
  return h("div", { class: muted ? "response muted" : "response" }, text);
}

function keyHint(keys: (string | Node)[], label: string, highlighted = false, action?: () => void): HTMLElement {
  const content = [h("kbd", {}, ...keys), h("span", { class: "key-label" }, label)];
  const className = highlighted ? "key-hint highlighted" : "key-hint";
  return action
    ? h("button", { class: className, type: "button", "aria-label": label, title: label, onclick: action }, ...content)
    : h("span", { class: className }, ...content);
}
