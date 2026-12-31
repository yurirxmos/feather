// The Settings window, mirroring `SettingsView` and `PlusSettingsView` in the macOS app.
// Credentials never reach this window: it sees masked keys and connection states only.

import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { h, featherIcon, moreIcon, personIcon, rowIcon, sectionIcon, sparkleIcon } from "./dom";
import { formatDate, t } from "./i18n";
// The original logos, shared with the macOS app (its `ProviderLogos` resources).
import openAILogo from "../../Sources/Feather/ProviderLogos/openai_logo.svg";
import openCodeLogo from "../../Sources/Feather/ProviderLogos/opencode_logo.png";
import claudeLogo from "../../Sources/Feather/ProviderLogos/claude_logo.png";

/** The models listed when Anthropic cannot be asked, as `ClaudeModelCatalog.fallbackModels` in the macOS app. */
const CLAUDE_FALLBACK_MODELS = ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5"];

/**
 * The one-line hint under the Feather Plus mode picker. Only these constant keys (localized
 * through `t`) reach the DOM; legacy and unknown stored modes fall back to Balanced.
 */
const PLUS_MODE_SUMMARIES: Record<"rapido" | "equilibrado" | "high", string> = {
  rapido: "Fast — instant answers",
  equilibrado: "Balanced — everyday writing",
  high: "High — more care for long or complex text",
};

type Connection = "openCodeGo" | "openAI" | "claude" | "featherPlus";
type Section = "general" | "replies" | "skills" | "connection" | "system";
/** A skill from Settings > Skills; the default one is `humanize` and cannot be removed. */
type Skill = { id: string; name: string; instructions: string; enabled: boolean };
const DEFAULT_SKILL_ID = "humanize";
/** The providers set up by pasting an API key. */
type KeyProvider = "openCodeGo" | "openAI" | "claude";

type AppInfo = {
  locale: string;
  platform: "windows" | "linux" | "other";
  /** On Linux, the display server. */
  session: "x11" | "wayland" | "unknown" | null;
  version: string;
  /** The Microsoft Store build updates only through the Store. */
  storeBuild: boolean;
  hotkeys: { id: string; label: string }[];
  openaiModels: string[];
};

type Settings = {
  connection: Connection;
  model: string;
  hotkey: string;
  includeScreenshot: boolean;
  customInstructions: string;
  replyTone: string;
  replyLength: string;
  replyLanguage: string;
  skills: Skill[];
  plusEnabled: boolean;
  plusProviderEnabled: boolean;
  /** Whether the panel shows its Debug section; only an admin's account can turn it on. */
  debugEnabled: boolean;
  hotkeyRegistered: boolean;
  launchAtLogin: boolean;
  onboardingCompleted: boolean | null;
};

type Credentials = { apiKey: string | null; claudeApiKey: string | null; openaiApiKey: string | null; plusSignedIn: boolean };
/** Usage is model cost in micro-dollars; it is shown as `percentUsed`, never as money. */
type PlusAccount = { email: string; plan: "monthly" | "yearly" | null; usage: { used: number; limit: number; percentUsed: number }[]; periodEnd: string | null; admin: boolean };
type Capability = { id: string; available: boolean };

const CANCELLED = "cancelled";

export async function startSettings(root: HTMLElement, info: AppInfo): Promise<void> {
  document.body.classList.add("settings-body");
  document.title = t("Feather Settings");
  void getCurrentWindow().setTitle(t("Feather Settings"));

  let settings = await invoke<Settings>("get_settings");
  let credentials = await invoke<Credentials>("credential_status");
  const capabilities = await invoke<Capability[]>("capabilities");
  let section: Section = isConnected() ? "general" : "connection";
  // The welcome guide runs once on every install, including ones that already have credentials.
  let onboardingStep: number | null = settings.onboardingCompleted ? null : 0;

  // Transient view state, like the macOS view's @State.
  /** The provider whose API key field is open. */
  let editingKey: KeyProvider | null = null;
  let claudeModels: string[] = [...CLAUDE_FALLBACK_MODELS];
  let loadingClaudeModels = false;
  let claudeModelsFailed = false;
  let models: string[] = [];
  let loadingModels = false;
  let modelsFailed = false;
  let openaiModels = [...info.openaiModels];
  let loadingOpenaiModels = false;
  let openaiModelsFailed = false;
  /** Only Feather Plus signs in; the other providers take a key. */
  let signingIn: "plus" | null = null;
  /** The provider row whose ⋯ menu is open. */
  let openMenu: Connection | null = null;

  // The ⋯ menu closes on a click elsewhere or Escape, and arrow keys move between its items.
  document.addEventListener("click", () => {
    if (openMenu === null) return;
    openMenu = null;
    render();
  });
  document.addEventListener("keydown", (event) => {
    if (openMenu === null) return;
    if (event.key === "Escape") {
      event.preventDefault();
      openMenu = null;
      render();
      return;
    }
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
    event.preventDefault();
    const items = [...document.querySelectorAll<HTMLButtonElement>(".row-menu [role=menuitem]")];
    const index = items.indexOf(document.activeElement as HTMLButtonElement);
    items[(index + (event.key === "ArrowDown" ? 1 : items.length - 1)) % items.length]?.focus();
  });
  let authError: string | null = null;
  let plusAccount: PlusAccount | null = null;
  let loadingAccount = false;
  let plusError: string | null = null;
  // Set when a Feather Plus account signs in, until its plan is known: then Settings asks once
  // whether to reply with Feather Plus, as the macOS app's `UseFeatherPlusAlert`.
  let offerFeatherPlus = false;
  /** The skill text open in the editor. A new skill has an id no skill uses yet. */
  let skillDraft: { id: string; name: string; instructions: string } | null = null;
  let skillsError: string | null = null;

  const sidebar = h("nav", { class: "sidebar", "aria-label": t("Feather Settings") });
  const detail = h("main", { class: "detail" });
  const shell = h("div", { class: "settings" }, sidebar, detail);
  const wizardView = h("div", { class: "onboarding" });

  function isConnected(): boolean {
    switch (settings.connection) {
      case "openCodeGo":
        return credentials.apiKey !== null;
      case "openAI":
        return credentials.openaiApiKey !== null;
      case "claude":
        return credentials.claudeApiKey !== null;
      case "featherPlus":
        return credentials.plusSignedIn;
    }
  }

  async function set(name: string, value: unknown): Promise<void> {
    settings = await invoke<Settings>("set_setting", { name, value });
    render();
  }

  function sections(): Section[] {
    return ["general", "replies", "skills", "connection", "system"];
  }

  function title(item: Section): string {
    return { general: t("General"), replies: t("Replies"), skills: t("Skills"), connection: t("Connection"), system: t("System") }[item];
  }

  /** Until the account has a Feather Plus plan, the sidebar offers Upgrade. */
  function offersPlus(): boolean {
    return settings.plusEnabled && !plusAccount?.plan;
  }

  function render(): void {
    if (onboardingStep !== null) {
      if (root.firstChild !== wizardView) root.replaceChildren(wizardView);
      renderOnboarding(onboardingStep);
      return;
    }
    if (root.firstChild !== shell) root.replaceChildren(shell);
    sidebar.replaceChildren(
      h(
        "ul",
        {},
        ...sections().map((item) =>
          h(
            "li",
            {},
            h(
              "button",
              {
                type: "button",
                class: item === section ? "section selected" : "section",
                "aria-current": item === section ? "page" : "false",
                onclick: () => {
                  section = item;
                  void refreshCredentials();
                },
              },
              h("span", { class: `section-icon ${item}`, "aria-hidden": "true" }, sectionIcon(item)),
              h("span", { class: "section-title" }, title(item)),
              item === "connection" && !isConnected() ? h("span", { class: "attention", role: "img", title: t("Needs attention"), "aria-label": t("Needs attention") }) : null,
            ),
          ),
        ),
      ),
      h(
        "div",
        { class: "sidebar-foot" },
        offersPlus()
          ? h(
              "button",
              { type: "button", class: "sidebar-action become-plus", "aria-label": t("Upgrade"), title: t("See Feather Plus plans on the website"), onclick: () => void invoke("open_plus_page", { page: "pricing" }) },
              sparkleIcon(),
              t("Upgrade"),
            )
          : null,
        h("button", { type: "button", class: "sidebar-action quit", "aria-label": t("Quit Feather"), onclick: () => void invoke("quit") }, rowIcon("power"), t("Quit Feather")),
      ),
    );

    const views: Record<Section, () => HTMLElement[]> = { general, replies, skills, connection, system };
    detail.replaceChildren(h("h1", {}, title(section)), ...views[section]());
  }

  // MARK: General

  function general(): HTMLElement[] {
    const hotkey = h(
      "select",
      { "aria-label": t("Open Feather"), onchange: (event) => void set("hotkey", (event.target as HTMLSelectElement).value) },
      ...info.hotkeys.map((option) => h("option", { value: option.id, selected: option.id === settings.hotkey }, option.label)),
    );
    const launchAtLogin = h("input", {
      type: "checkbox",
      id: "launch-at-login",
      checked: settings.launchAtLogin,
      onchange: (event) => {
        // The system can refuse, so a failure puts the checkbox back to what the system reports.
        void set("launchAtLogin", (event.target as HTMLInputElement).checked).catch(render);
      },
    });
    return [
      ...(settings.plusEnabled ? [account()] : []),
      ...(plusAccount?.plan ? [plusModeGroup()] : []),
      ...(plusAccount?.admin ? [debugGroup()] : []),
      group(t("Shortcut"), [row(t("Open Feather"), hotkey)], shortcutNote()),
      group(t("Startup"), [
        h(
          "label",
          { class: "row toggle", for: "launch-at-login" },
          h("span", { class: "label" }, t("Open Feather at login"), h("small", {}, t("Starts Feather in the background when you sign in to your computer."))),
          launchAtLogin,
        ),
      ]),
      group(t("About"), [
        row(t("Version"), h("span", { class: "secondary" }, info.version)),
        // Store builds update only through the Microsoft Store, so they have no update check.
        ...(info.storeBuild
          ? []
          : [h("div", { class: "row" }, textButton("refresh", t("Check for Updates…"), () => void invoke("check_for_updates")))]),
        h("div", { class: "row" }, textButton("guide", t("Show Welcome Guide…"), () => void set("onboardingCompleted", false).then(startOnboarding))),
      ]),
    ];
  }

  // MARK: Replies

  function replies(): HTMLElement[] {
    const screenshot = h("input", {
      type: "checkbox",
      id: "include-screenshot",
      checked: settings.includeScreenshot,
      onchange: (event) => void set("includeScreenshot", (event.target as HTMLInputElement).checked),
    });
    const instructions = h("textarea", {
      rows: "5",
      "aria-label": t("Instructions"),
      placeholder: t("For example: Write in a friendly tone and keep replies short."),
    });
    instructions.value = settings.customInstructions;
    let saveTimer: number | undefined;
    // One-click instructions, mirroring `InstructionsEditor` in the macOS app.
    const suggestions = [
      [t("No emojis"), t("Do not use emojis.")],
      [t("No em dashes"), t("Do not use em dashes.")],
      [t("Keep it short"), t("Keep replies short and to the point.")],
      [t("Friendly tone"), t("Write in a warm, friendly tone.")],
    ].map(([label, instruction]) => {
      const add = () => {
        const current = instructions.value.trim();
        instructions.value = current ? `${current}\n${instruction}` : instruction;
        instructions.dispatchEvent(new Event("input"));
      };
      return { instruction, button: textButton("plus", label, add) };
    });
    const updateSuggestions = () => {
      for (const { instruction, button } of suggestions) button.disabled = instructions.value.includes(instruction);
    };
    updateSuggestions();
    instructions.addEventListener("input", () => {
      updateSuggestions();
      window.clearTimeout(saveTimer);
      saveTimer = window.setTimeout(async () => {
        settings = await invoke<Settings>("set_setting", { name: "customInstructions", value: instructions.value });
      }, 400);
    });

    return [
      group(
        t("Instructions"),
        [instructions, h("div", { class: "suggestions" }, ...suggestions.map(({ button }) => button))],
        footnote(t("Feather follows these in every reply. Write your own or add a suggestion.")),
      ),
      group(
        t("Context"),
        [
          h(
            "label",
            { class: "row toggle", for: "include-screenshot" },
            h("span", { class: "label" }, t("Include a screenshot of the active window"), h("small", {}, t("Gives the model visual context."))),
            screenshot,
          ),
        ],
        footnote(t("Nothing is captured until you press the shortcut, and the context is discarded when the panel closes.")),
      ),
      replyStyle(),
      ...(settings.plusEnabled ? [replySync()] : []),
    ];
  }

  // MARK: Skills

  /** Skills are instructions added to every reply, switched on or off, mirroring the macOS app's Skills. */
  function skills(): HTMLElement[] {
    const rows = settings.skills.map((skill) => skillRow(skill));
    const editor = skillDraft ? [skillEditor(skillDraft)] : [];
    const actions = h(
      "div",
      { class: "row" },
      textButton("plus", t("Add"), openNewSkill, { "aria-label": t("Add skill") }),
      textButton("restore", t("Restore default"), () => void changeSkills(() => invoke<Skill[]>("restore_default_skill")).then(render), { "aria-label": t("Restore default skill") }),
    );
    return [
      group(null, [...rows, ...editor, actions], footnote(t("On skills apply to every reply."))),
      ...(skillsError ? [error(skillsError)] : []),
    ];
  }

  function skillRow(skill: Skill): HTMLElement {
    const toggleId = `skill-toggle-${skill.id}`;
    const nameId = `skill-name-${skill.id}`;
    const toggle = h("input", {
      type: "checkbox",
      id: toggleId,
      checked: skill.enabled,
      onchange: (event) => {
        const enabled = (event.target as HTMLInputElement).checked;
        void changeSkills(() => invoke<Skill[]>("save_skills", { skills: settings.skills.map((item) => (item.id === skill.id ? { ...item, enabled } : item)) })).then(render);
      },
    });
    // The labels are fixed strings; the skill's name is only referenced, to tell the rows apart.
    const edit = textButton(
      "edit",
      t("Edit"),
      () => {
        skillDraft = { id: skill.id, name: skill.name, instructions: skill.instructions };
        skillsError = null;
        render();
      },
      { "aria-label": t("Edit skill"), "aria-describedby": nameId },
    );
    const remove =
      skill.id === DEFAULT_SKILL_ID
        ? null
        : textButton(
            "remove",
            t("Remove"),
            () => void changeSkills(() => invoke<Skill[]>("save_skills", { skills: settings.skills.filter((item) => item.id !== skill.id) })).then(render),
            { "aria-label": t("Remove skill"), "aria-describedby": nameId },
          );
    return h(
      "div",
      { class: "row skill" },
      h("label", { class: "label", for: toggleId }, skillGlyph(skill), h("span", { class: "skill-name", id: nameId }, skill.name)),
      h("div", { class: "row-actions inline" }, edit, remove, toggle),
    );
  }

  /** A glyph for the skill row, so the list is not just names. */
  function skillGlyph(skill: Skill): HTMLElement {
    return h("span", { class: "skill-glyph", "aria-hidden": "true" }, sectionIcon(skill.id === DEFAULT_SKILL_ID ? "skills" : "replies"));
  }

  function skillEditor(draft: { id: string; name: string; instructions: string }): HTMLElement {
    const name = h("input", { type: "text", "aria-label": t("Skill name"), placeholder: t("Skill name"), oninput: (event) => (draft.name = (event.target as HTMLInputElement).value) });
    name.value = draft.name;
    const instructions = h("textarea", {
      rows: "4",
      "aria-label": t("Instructions"),
      placeholder: t("For example: Keep replies under three sentences."),
      oninput: (event) => (draft.instructions = (event.target as HTMLTextAreaElement).value),
    });
    instructions.value = draft.instructions;
    const cancel = textButton("cancel", t("Cancel"), () => {
      skillDraft = null;
      skillsError = null;
      render();
    });
    const save = textButton("success", t("Save"), () => void saveSkillDraft(draft), { class: "with-icon primary" });
    return h("div", { class: "skill-editor" }, name, instructions, h("div", { class: "row-actions inline" }, cancel, save));
  }

  function openNewSkill(): void {
    skillDraft = { id: `skill-${Date.now().toString(36)}`, name: "", instructions: "" };
    skillsError = null;
    render();
  }

  async function saveSkillDraft(draft: { id: string; name: string; instructions: string }): Promise<void> {
    const exists = settings.skills.some((skill) => skill.id === draft.id);
    const next = exists
      ? settings.skills.map((skill) => (skill.id === draft.id ? { ...skill, name: draft.name.trim(), instructions: draft.instructions.trim() } : skill))
      : [...settings.skills, { id: draft.id, name: draft.name.trim(), instructions: draft.instructions.trim(), enabled: true }];
    if (await changeSkills(() => invoke<Skill[]>("save_skills", { skills: next }))) skillDraft = null;
    render();
  }

  /** Runs a change to the skills and keeps the list Rust returns. A refusal is shown under the list. */
  async function changeSkills(change: () => Promise<Skill[]>): Promise<boolean> {
    try {
      settings.skills = await change();
      skillsError = null;
      return true;
    } catch (failure) {
      skillsError = t(String(failure));
      return false;
    }
  }

  /**
   * Whether these settings follow the user to other computers (`reply_sync` in Rust), mirroring
   * `ReplySyncSection` in the macOS app. Signed out, it points to the sign-in under General.
   */
  function replySync(): HTMLElement {
    const status = credentials.plusSignedIn
      ? h("span", { class: "label" }, t("Saved to your account"), h("small", {}, t("Every computer signed in to your Feather account uses these settings.")))
      : h("span", { class: "label" }, t("Use these settings on every computer"), h("small", {}, t("Sign in to a free Feather account to keep them in sync.")));
    const action = credentials.plusSignedIn
      ? null
      : textButton("person", t("Go to Account"), () => ((section = "general"), render()));
    return group(t("Sync"), [h("div", { class: "row" }, status, action)]);
  }

  /** How replies read: tone, length, and language, mirroring `ReplyStyleSection` in the macOS app. */
  function replyStyle(): HTMLElement {
    const picker = (label: string, name: "replyTone" | "replyLength" | "replyLanguage", options: [string, string][]) =>
      row(
        label,
        h(
          "select",
          { "aria-label": label, onchange: (event) => void set(name, (event.target as HTMLSelectElement).value) },
          ...options.map(([value, text]) => h("option", { value, selected: settings[name] === value }, text)),
        ),
      );
    return group(
      t("Style"),
      [
        picker(t("Tone"), "replyTone", [
          ["natural", t("Natural")],
          ["friendly", t("Friendly")],
          ["professional", t("Professional")],
          ["casual", t("Casual")],
        ]),
        picker(t("Length"), "replyLength", [
          ["matchRequest", t("Match the request")],
          ["short", t("Short")],
          ["detailed", t("Detailed")],
        ]),
        picker(t("Language"), "replyLanguage", [
          ["conversation", t("Same as the conversation")],
          ["english", t("English")],
          ["portuguese", t("Portuguese")],
        ]),
      ],
      footnote(t("Applies to every reply. Your instructions above can refine it.")),
    );
  }

  // MARK: Connection

  // Providers that are set up come first, with the one in use marked; the rest wait below with a
  // Set Up button. Which one is in use after credentials change is decided in Rust
  // (`connection_after_setup_change`), which emits "settings-changed".

  const ORDER: Connection[] = ["featherPlus", "openAI", "claude", "openCodeGo"];

  function providers(): Connection[] {
    return ORDER.filter((id) => id !== "featherPlus" || settings.plusProviderEnabled);
  }

  function isSetUp(id: Connection): boolean {
    switch (id) {
      case "openCodeGo":
        return credentials.apiKey !== null;
      case "openAI":
        return credentials.openaiApiKey !== null;
      case "claude":
        return credentials.claudeApiKey !== null;
      case "featherPlus":
        return credentials.plusSignedIn;
    }
  }

  function providerName(id: Connection): string {
    return { featherPlus: t("Feather Plus"), openAI: t("OpenAI"), claude: t("Claude"), openCodeGo: t("OpenCode Go") }[id];
  }

  /**
   * The Connection pane. `compact` is the welcome guide's shorter version: it hides the Model
   * section and the secondary provider menus, keeping the Plus card, the provider rows and the
   * key entry unchanged. Settings > Connection uses the full version.
   */
  function connection(compact = false): HTMLElement[] {
    const views: HTMLElement[] = [];
    // Feather Plus is set apart above the free providers.
    if (providers().includes("featherPlus")) views.push(group(null, [plusCard(compact)]));
    views.push(
      group(
        t("Free plan"),
        freeRows(compact),
        footnote(
          compact
            ? t("Use your own API key or Feather Plus. You can change this later in Settings.")
            : t("Use your own OpenAI, Claude, or OpenCode Go API key. Keys are stored in your system's secure credential storage."),
        ),
      ),
    );
    // Feather Plus picks its own model, so there is nothing to choose. The guide hides this.
    if (!compact && isSetUp(settings.connection) && settings.connection !== "featherPlus") {
      views.push(group(t("Model"), [modelEditor()], modelFootnote()));
    }
    if (authError) views.push(error(authError));
    return views;
  }

  /** Ready providers first; the ones still to set up below them, dimmed. */
  function freeRows(compact = false): HTMLElement[] {
    const free: Connection[] = ["openAI", "claude", "openCodeGo"];
    const ready = free.filter(isSetUp);
    const pending = free.filter((id) => !isSetUp(id));
    return [...ready, ...pending].map((id) => providerRow(id, compact));
  }

  function plusCard(compact = false): HTMLElement {
    const setUpAlready = isSetUp("featherPlus");
    const perks = setUpAlready
      ? null
      : h(
          "ul",
          { class: "perks" },
          ...[t("Answers your questions"), t("No API key to manage"), t("$4 a month or $36 a year")].map((perk) => h("li", {}, perk)),
        );
    return h(
      "div",
      { class: "row plus-card" },
      h(
        "div",
        { class: "plus-card-head" },
        providerIcon("featherPlus"),
        h(
          "span",
          { class: "label" },
          h("strong", {}, t("Feather Plus")),
          h("small", {}, setUpAlready ? providerDetail("featherPlus") : t("No API key, and it also answers questions. Paid plan.")),
        ),
        providerAccessory("featherPlus", compact),
      ),
      perks,
    );
  }

  function providerRow(id: Connection, compact = false): HTMLElement {
    const main = h(
      "div",
      { class: isSetUp(id) || id === "featherPlus" ? "row provider" : "row provider pending" },
      providerIcon(id),
      h("span", { class: "label" }, h("span", {}, providerName(id)), h("small", { class: id !== "featherPlus" && isSetUp(id) ? "mono" : "" }, providerDetail(id))),
      providerAccessory(id, compact),
    );
    if (editingKey === id) return h("div", { class: "provider-group" }, main, keyForm(id));
    return main;
  }

  /** Feather Plus uses Feather's mark, the app icon's white feather on blue; Claude its mark in white on its orange; OpenAI and OpenCode Go their black logos on white. */
  function providerIcon(id: Connection): HTMLElement {
    if (id === "featherPlus") return h("span", { class: "provider-icon featherPlus", "aria-hidden": "true" }, featherIcon("feather-mark"));
    return h(
      "span",
      { class: `provider-icon logo ${id}`, "aria-hidden": "true" },
      h("img", { src: { openAI: openAILogo, claude: claudeLogo, openCodeGo: openCodeLogo }[id], alt: "" }),
    );
  }

  function providerDetail(id: Connection): string {
    if (!isSetUp(id)) {
      return {
        featherPlus: t("No API key, and it also answers questions. Paid plan."),
        openAI: t("Paste an OpenAI API key from the Platform."),
        claude: t("Paste an Anthropic API key from the Console."),
        openCodeGo: t("Paste an OpenCode Go API key. Free."),
      }[id];
    }
    switch (id) {
      case "openCodeGo":
        return credentials.apiKey ?? "";
      case "claude":
        return credentials.claudeApiKey ?? "";
      case "openAI":
        return credentials.openaiApiKey ?? "";
      case "featherPlus":
        if (!plusAccount) return t("Signed in");
        return plusAccount.plan === "yearly" ? t("Yearly plan") : plusAccount.plan === "monthly" ? t("Monthly plan") : t("No plan yet");
    }
  }

  /**
   * An icon button with its label as accessible name and as a quick tooltip (`data-tip`, see
   * styles.css), like the macOS app's `iconButton` with `.help`.
   */
  function iconButton(icon: Parameters<typeof rowIcon>[0], label: string, onclick: () => void, attributes: Record<string, string | boolean> = {}): HTMLElement {
    // A tooltip names the action; the trailing "…" belongs on buttons that open something.
    return h("button", { type: "button", class: `icon-button row-action ${icon}`, "data-tip": label.replace(/…$/, ""), "aria-label": label, onclick, ...attributes }, rowIcon(icon));
  }

  /** A button with visible text after a decorative icon. `attributes` can name it more precisely than the text does. */
  function textButton(icon: Parameters<typeof rowIcon>[0], label: string, onclick: () => void, attributes: Record<string, string | boolean> = {}): HTMLButtonElement {
    return h("button", { type: "button", class: "with-icon", "aria-label": label, onclick, ...attributes }, rowIcon(icon), label);
  }

  /**
   * The row's actions: a labelled Set Up, Use, or In use state, a Choose a plan button while a
   * signed-in account has no plan, and the ⋯ menu for the rest.
   */
  function providerAccessory(id: Connection, compact = false): HTMLElement {
    const busy = id === "featherPlus" && signingIn === "plus";
    if (busy) {
      return h(
        "span",
        { class: "inline row-actions" },
        h("span", { class: "spinner", "aria-hidden": "true" }),
        iconButton("cancel", t("Cancel"), () => void invoke("cancel_sign_in")),
      );
    }
    if (!isSetUp(id)) {
      if (editingKey === id) return h("span");
      return h(
        "span",
        { class: "inline row-actions" },
        textButton(id === "featherPlus" ? "person" : "key", t("Set Up…"), () => setUp(id), {
          disabled: signingIn !== null,
          "aria-label": t("Set up {provider}", { provider: providerName(id) }),
        }),
      );
    }
    let status: HTMLElement;
    if (id === "featherPlus" && plusAccount && !plusAccount.plan) {
      status = textButton("card", t("Choose a plan…"), () => void invoke("open_plus_page", { page: "pricing" }));
    } else if (settings.connection === id) {
      status = h("span", { class: "status in-use", title: t("In use") }, rowIcon("check"), h("span", {}, t("In use")));
    } else {
      status = textButton(
        "circle",
        t("Use"),
        async () => {
          await set("connection", id);
          if (id === "openCodeGo" && models.length === 0) loadModels();
          if (id === "openAI") loadOpenaiModels();
          if (id === "claude") loadClaudeModels();
        },
        { "aria-label": t("Use {provider}", { provider: providerName(id) }) },
      );
    }
    // The guide hides the secondary menu (Replace/Remove Key/Manage); Settings keeps it.
    return h("span", { class: "inline row-actions" }, status, ...(compact ? [] : providerActions(id)));
  }

  /**
   * The row's secondary actions, in a menu behind a ⋯ button, like the macOS app's row menus.
   * Destructive actions are tinted red.
   */
  function providerActions(id: Connection): HTMLElement[] {
    const menus: Record<Connection, { icon: Parameters<typeof rowIcon>[0]; label: string; destructive?: boolean; run: () => void | Promise<void> }[]> = {
      openCodeGo: [
        { icon: "key", label: t("Replace…"), run: () => ((editingKey = "openCodeGo"), render()) },
        {
          icon: "remove",
          label: t("Remove Key"),
          destructive: true,
          run: async () => {
            credentials = await invoke<Credentials>("delete_api_key");
            models = [];
            render();
          },
        },
      ],
      claude: [
        { icon: "key", label: t("Replace…"), run: () => ((editingKey = "claude"), render()) },
        {
          icon: "remove",
          label: t("Remove Key"),
          destructive: true,
          run: async () => {
            credentials = await invoke<Credentials>("delete_claude_api_key");
            claudeModels = [...CLAUDE_FALLBACK_MODELS];
            render();
          },
        },
      ],
      openAI: [
        { icon: "key", label: t("Replace…"), run: () => ((editingKey = "openAI"), render()) },
        {
          icon: "remove",
          label: t("Remove Key"),
          destructive: true,
          run: async () => {
            credentials = await invoke<Credentials>("delete_openai_api_key");
            openaiModels = [...info.openaiModels];
            render();
          },
        },
      ],
      featherPlus: [{ icon: "person", label: t("Manage…"), run: () => ((section = "general"), render(), loadAccount()) }],
    };
    const items = menus[id];
    const open = openMenu === id;
    const button = h(
      "button",
      {
        type: "button",
        class: "icon-button more-button",
        "data-tip": t("More"),
        "aria-label": t("More"),
        "aria-haspopup": "menu",
        "aria-expanded": String(open),
        onclick: (event: Event) => {
          event.stopPropagation();
          openMenu = open ? null : id;
          render();
          if (!open) document.querySelector<HTMLButtonElement>(".row-menu [role=menuitem]")?.focus();
        },
      },
      moreIcon(),
    );
    if (!open) return [h("span", { class: "more" }, button)];
    const menu = h(
      "div",
      { class: "row-menu", role: "menu" },
      ...items.map((item) =>
        h(
          "button",
          {
            type: "button",
            role: "menuitem",
            class: item.destructive ? "destructive" : "",
            "aria-label": item.label,
            onclick: (event: Event) => {
              event.stopPropagation();
              openMenu = null;
              void item.run();
              render();
            },
          },
          rowIcon(item.icon),
          item.label,
        ),
      ),
    );
    return [h("span", { class: "more" }, button, menu)];
  }

  function setUp(id: Connection): void {
    authError = null;
    switch (id) {
      case "openCodeGo":
      case "openAI":
      case "claude":
        editingKey = id;
        render();
        return;
      case "featherPlus":
        void signInPlus();
        return;
    }
  }

  function keyForm(id: KeyProvider): HTMLElement {
    let revealed = false;
    const input = h("input", { type: "password", placeholder: t("Paste your key"), autocomplete: "off", spellcheck: "false", "aria-label": t("API key") });
    const reveal = h(
      "button",
      { type: "button", class: "key-reveal", "aria-label": t("Show API key"), "aria-pressed": "false", "data-tip": t("Show API key") },
      rowIcon("eye"),
    );
    reveal.addEventListener("click", (event) => {
      event.preventDefault();
      revealed = !revealed;
      input.type = revealed ? "text" : "password";
      const label = t(revealed ? "Hide API key" : "Show API key");
      reveal.replaceChildren(rowIcon(revealed ? "eyeOff" : "eye"));
      reveal.setAttribute("aria-label", label);
      reveal.setAttribute("aria-pressed", String(revealed));
      reveal.setAttribute("data-tip", label);
      input.focus();
    });
    const save = h("button", { type: "submit", class: "with-icon primary", "aria-label": t("Save"), disabled: true }, rowIcon("success"), t("Save"));
    input.addEventListener("input", () => (save.disabled = input.value.trim() === ""));
    queueMicrotask(() => input.focus());
    return h(
      "form",
      {
        class: "row key-form",
        onsubmit: async (event) => {
          event.preventDefault();
          const apiKey = input.value;
          input.value = "";
          try {
            if (id === "claude") {
              credentials = await invoke<Credentials>("save_claude_api_key", { apiKey });
              claudeModels = [...CLAUDE_FALLBACK_MODELS];
            } else if (id === "openAI") {
              credentials = await invoke<Credentials>("save_openai_api_key", { apiKey });
              openaiModels = [...info.openaiModels];
            } else {
              credentials = await invoke<Credentials>("save_api_key", { apiKey });
              models = [];
            }
            editingKey = null;
            authError = null;
            render();
            if (id === "claude") loadClaudeModels();
            else if (id === "openAI") loadOpenaiModels();
            else loadModels();
          } catch (problem) {
            authError = String(problem);
            render();
          }
        },
      },
      h("span", { class: "key-field" }, input, reveal),
      textButton("cancel", t("Cancel"), () => ((editingKey = null), render())),
      save,
    );
  }

  function modelEditor(): HTMLElement {
    if (settings.connection === "openAI") {
      const options = openaiModels.includes(settings.model) ? openaiModels : [...openaiModels, settings.model];
      return row(
        t("Model"),
        h(
          "span",
          { class: "inline" },
          h(
            "select",
            { "aria-label": t("Model"), disabled: loadingOpenaiModels, onchange: (event) => void set("model", (event.target as HTMLSelectElement).value) },
            ...options.map((model) => h("option", { value: model, selected: model === settings.model }, model)),
          ),
          loadingOpenaiModels
            ? h("span", { class: "spinner", "aria-hidden": "true" })
            : h("button", { type: "button", class: "icon-button", title: t("Refresh"), "aria-label": t("Refresh"), onclick: loadOpenaiModels }, rowIcon("refresh")),
        ),
      );
    }
    if (settings.connection === "claude") {
      const options = claudeModels.includes(settings.model) ? claudeModels : [...claudeModels, settings.model];
      return row(
        t("Model"),
        h(
          "span",
          { class: "inline" },
          h(
            "select",
            { "aria-label": t("Model"), disabled: loadingClaudeModels, onchange: (event) => void set("model", (event.target as HTMLSelectElement).value) },
            ...options.map((model) => h("option", { value: model, selected: model === settings.model }, model)),
          ),
          loadingClaudeModels
            ? h("span", { class: "spinner", "aria-hidden": "true" })
            : h("button", { type: "button", class: "icon-button", title: t("Refresh"), "aria-label": t("Refresh"), onclick: loadClaudeModels }, rowIcon("refresh")),
        ),
      );
    }
    const options = [...new Set([...models, settings.model])].sort((a, b) => a.localeCompare(b, undefined, { sensitivity: "base" }));
    const noKey = credentials.apiKey === null;
    return row(
      t("Model"),
      h(
        "span",
        { class: "inline" },
        h(
          "select",
          { "aria-label": t("Model"), disabled: noKey || loadingModels, onchange: (event) => void set("model", (event.target as HTMLSelectElement).value) },
          ...options.map((model) => h("option", { value: model, selected: model === settings.model }, model)),
        ),
        loadingModels
          ? h("span", { class: "spinner", "aria-hidden": "true" })
          : h("button", { type: "button", class: "icon-button", disabled: noKey, title: t("Refresh"), "aria-label": t("Refresh"), onclick: loadModels }, rowIcon("refresh")),
      ),
    );
  }

  function modelFootnote(): HTMLElement | null {
    if (settings.connection === "openAI") {
      return openaiModelsFailed ? error(t("Couldn't load the models. Check your key and connection.")) : null;
    }
    if (settings.connection === "claude") {
      return claudeModelsFailed ? error(t("Couldn't load the models. Check your key and connection.")) : null;
    }
    if (settings.connection !== "openCodeGo") return null;
    if (modelsFailed) return error(t("Couldn't load the models. Check your key and connection."));
    return null;
  }

  /** Asks OpenAI which chat models the key can use; the built-in list stays if that fails. */
  function loadOpenaiModels(): void {
    if (loadingOpenaiModels || credentials.openaiApiKey === null) return;
    loadingOpenaiModels = true;
    openaiModelsFailed = false;
    render();
    invoke<string[]>("openai_models")
      .then((fetched) => (openaiModels = fetched))
      .catch(() => (openaiModelsFailed = true))
      .finally(() => {
        loadingOpenaiModels = false;
        render();
      });
  }

  /** Asks Anthropic which models the key can use; the built-in list stays if that fails. */
  function loadClaudeModels(): void {
    if (loadingClaudeModels || credentials.claudeApiKey === null) return;
    loadingClaudeModels = true;
    claudeModelsFailed = false;
    render();
    invoke<string[]>("claude_models")
      .then((fetched) => (claudeModels = fetched))
      .catch(() => (claudeModelsFailed = true))
      .finally(() => {
        loadingClaudeModels = false;
        render();
      });
  }

  function loadModels(): void {
    if (loadingModels || credentials.apiKey === null) return;
    loadingModels = true;
    modelsFailed = false;
    render();
    invoke<string[]>("opencode_models")
      .then((fetched) => (models = fetched))
      .catch(() => (modelsFailed = true))
      .finally(() => {
        loadingModels = false;
        render();
      });
  }

  // MARK: Account

  /** The three modes a paying Feather Plus account can pick; the server maps each to its model. */
  function plusModeGroup(): HTMLElement {
    const options: [string, string][] = [
      ["rapido", t("Fast")],
      ["equilibrado", t("Balanced")],
      ["high", t("High")],
    ];
    const mode = settings.model === "rapido" || settings.model === "high" ? settings.model : "equilibrado";
    return group(
      t("Reply mode"),
      [
        row(
          t("Mode"),
          h(
            "select",
            { "aria-label": t("Reply mode"), onchange: (event) => void set("model", (event.target as HTMLSelectElement).value) },
            ...options.map(([value, text]) => h("option", { value, selected: settings.model === value }, text)),
          ),
        ),
      ],
      footnote(t(PLUS_MODE_SUMMARIES[mode])),
    );
  }

  /** The panel's Debug section, for admins only. Only this switch is stored. */
  function debugGroup(): HTMLElement {
    const toggle = h("input", {
      type: "checkbox",
      id: "debug-enabled",
      checked: settings.debugEnabled,
      onchange: (event) => void set("debugEnabled", (event.target as HTMLInputElement).checked),
    });
    return group(
      t("Debug"),
      [
        h(
          "label",
          { class: "row toggle", for: "debug-enabled" },
          h(
            "span",
            { class: "label" },
            t("Show debug details in the panel"),
            h("small", {}, t("Shows the context and screenshot sent, and what the server did with them, below each reply. Nothing is saved or logged.")),
          ),
          toggle,
        ),
      ],
    );
  }

  /** Who is signed in, with the plan under the address and the actions as icons, like the provider rows. */
  function profileRow(account: PlusAccount | null): HTMLElement {
    const plan = account?.plan ? badge(account.plan === "yearly" ? t("Feather Plus · Yearly") : t("Feather Plus · Monthly")) : account ? h("span", { class: "secondary" }, t("Free account")) : h("span");
    return h(
      "div",
      { class: "row profile" },
      h("span", { class: "avatar", "aria-hidden": "true" }, account ? account.email.charAt(0).toUpperCase() : ""),
      h(
        "span",
        { class: "label" },
        account ? h("strong", { class: "selectable" }, account.email) : loadingAccount ? h("span", { class: "spinner", "aria-hidden": "true" }) : h("span"),
        plan,
      ),
      h(
        "span",
        { class: "inline row-actions" },
        account?.plan ? iconButton("card", t("Manage subscription…"), () => void invoke("open_plus_page", { page: "account" })) : null,
        iconButton("signOut", t("Sign out"), async () => {
          credentials = await invoke<Credentials>("plus_sign_out");
          plusAccount = null;
          plusError = null;
          render();
          // Signing out is how you switch accounts, so open the sign-in right away.
          void signInPlus();
        }),
      ),
    );
  }

  /** The Feather account at the top of General: who is signed in, the plan, this month's usage, and sign-in or sign-out. Plans are bought on the website, from Upgrade. */
  function account(): HTMLElement {
    if (!credentials.plusSignedIn) {
      const busy = signingIn === "plus";
      const actions = busy
        ? [h("span", { class: "spinner", "aria-hidden": "true" }), textButton("cancel", t("Cancel"), () => void invoke("cancel_sign_in"))]
        : [textButton("person", t("Sign in…"), () => void signInPlus())];
      const row = h(
        "div",
        { class: "row profile" },
        h("span", { class: "avatar signed-out", "aria-hidden": "true" }, personIcon()),
        h("span", { class: "label" }, h("strong", {}, t("Not signed in")), h("span", { class: "secondary" }, t("Free. Keeps your reply settings on every computer."))),
        h("span", { class: "inline row-actions" }, ...actions),
      );
      return group(t("Account"), [row], plusError ? error(plusError) : footnote(t("Sign-in continues in your browser.")));
    }

    const account = plusAccount;
    const usage = account?.plan
      ? account.usage.map((usage) =>
          h(
            "div",
            { class: "row usage" },
            h("div", { class: "spread" }, h("span", {}, t("This month's allowance")), h("span", { class: "secondary" }, t("{percent}% used", { percent: usage.percentUsed }))),
            h("progress", { value: String(usage.percentUsed), max: "100", class: usage.used >= usage.limit ? "exhausted" : "" }),
          ),
        )
      : [];
    const foot = plusError
      ? h("p", { class: "footnote error-text" }, warningSign(), `${plusError} `, textButton("refresh", t("Retry"), loadAccount, { class: "with-icon link" }))
      : account?.plan && account.periodEnd
        ? footnote(t("Resets on {date}.", { date: formatDate(account.periodEnd) }))
        : null;
    return group(t("Account"), [profileRow(account), ...usage], foot);
  }

  async function signInPlus(): Promise<void> {
    signingIn = "plus";
    plusError = null;
    render();
    try {
      credentials = await invoke<Credentials>("sign_in_plus");
      // Signing in may have switched the provider in Rust; read it before deciding to ask.
      settings = await invoke<Settings>("get_settings");
      offerFeatherPlus = true;
      loadAccount();
    } catch (problem) {
      if (problem !== CANCELLED) plusError = String(problem);
    }
    signingIn = null;
    render();
  }

  function loadAccount(): void {
    if (!credentials.plusSignedIn || loadingAccount) return;
    loadingAccount = true;
    plusError = null;
    render();
    invoke<PlusAccount | null>("plus_account")
      .then((account) => {
        plusAccount = account;
        if (offerFeatherPlus && account?.plan) {
          offerFeatherPlus = false;
          if (settings.connection !== "featherPlus") askToUseFeatherPlus();
        }
      })
      .catch(async (problem: { unauthorized: boolean; message: string }) => {
        plusError = problem.message;
        if (problem.unauthorized) {
          plusAccount = null;
          credentials = await invoke<Credentials>("credential_status");
        }
      })
      .finally(() => {
        loadingAccount = false;
        render();
      });
  }

  // MARK: System

  function system(): HTMLElement[] {
    const available = (id: string) => capabilities.find((capability) => capability.id === id)?.available ?? false;
    const rows = [
      capabilityRow(t("Read the context around your cursor"), t("Reads the focused field, the selection, and the window's text through accessibility."), available("focused-context")),
      capabilityRow(t("Capture the active window"), t("Attaches a screenshot of the window you were using."), available("window-screenshot")),
      capabilityRow(t("Paste replies"), t("Pastes the reply into the field you were typing in."), available("automatic-insertion")),
    ];
    let note: string;
    if (info.platform === "linux" && info.session === "wayland") {
      note = t(
        "Feather is running in a Wayland session. Wayland does not let apps look at or type into other windows, so Feather reads the app in front through accessibility and copies each reply for you to paste.",
      );
    } else if (info.platform === "linux") {
      note = t("Some apps only share their text when assistive technologies are enabled. If context is missing, turn on accessibility support in your desktop settings.");
    } else {
      note = t("Windows needs no extra permissions. Apps that run as administrator cannot be read or pasted into unless Feather also runs as administrator.");
    }
    return [group(t("What Feather can do here"), rows, footnote(note))];
  }

  /**
   * What to say under the shortcut. On Wayland an app cannot listen for a global shortcut, so the
   * desktop's own keyboard settings must run Feather with `--prompt`; elsewhere the only problem is
   * another app owning the shortcut.
   */
  function shortcutNote(): HTMLElement | null {
    if (info.platform === "linux" && info.session === "wayland") {
      return footnote(
        t("Wayland does not let apps listen for a global shortcut. In your desktop's keyboard settings, add a shortcut that runs Feather with the --prompt option, or open Feather from its tray menu."),
      );
    }
    return settings.hotkeyRegistered ? null : error(t("Another app is using this shortcut. Choose a different one."));
  }

  /** Asks whether to switch replies to Feather Plus, naming the provider in use now. */
  function askToUseFeatherPlus(): void {
    const current = providerName(settings.connection);
    const dialog = h(
      "dialog",
      { class: "confirm", "aria-labelledby": "confirm-title" },
      h("div", { class: "confirm-icon", "aria-hidden": "true" }, featherIcon("feather-mark")),
      h("h2", { id: "confirm-title" }, t("Use Feather Plus for replies?")),
      h("p", {}, t("Feather is using {provider} now. You can switch again in Settings > Connection anytime.", { provider: current })),
      h(
        "div",
        { class: "confirm-actions" },
        h("button", { type: "button", onclick: () => dialog.close() }, t("Keep {provider}", { provider: current })),
        h(
          "button",
          {
            type: "button",
            class: "primary",
            onclick: async () => {
              dialog.close();
              await set("connection", "featherPlus");
            },
          },
          t("Use Feather Plus"),
        ),
      ),
    );
    dialog.addEventListener("close", () => dialog.remove());
    document.body.append(dialog);
    dialog.showModal();
    dialog.querySelector<HTMLButtonElement>(".primary")?.focus();
  }

  // MARK: Onboarding

  // The first-run welcome guide, mirroring `OnboardingView` in the macOS app. Windows needs no
  // permissions, so it has no permissions step: welcome, connect, try it out.

  const STEPS = ["welcome", "connect", "try"] as const;
  // One element for the whole guide: the window regains focus when the panel closes, which
  // re-renders, and the reply pasted into the box must survive that.
  const sample = h("textarea", { rows: "4", "aria-label": t("Try it out"), placeholder: t("Your reply appears here") });

  function startOnboarding(): void {
    onboardingStep = 0;
    render();
  }

  async function finishOnboarding(): Promise<void> {
    onboardingStep = null;
    section = "general";
    await set("onboardingCompleted", true);
  }

  function renderOnboarding(step: number): void {
    const name = STEPS[step];
    const last = step === STEPS.length - 1;
    const shortcut = info.hotkeys.find((option) => option.id === settings.hotkey)?.label ?? settings.hotkey;
    const go = (to: number) => () => {
      onboardingStep = to;
      render();
    };

    let body: HTMLElement[];
    if (name === "welcome") {
      const launchAtLogin = h("input", {
        type: "checkbox",
        id: "onboarding-launch-at-login",
        checked: settings.launchAtLogin,
        onchange: (event) => {
          // The guide starts unchecked; the system can refuse, so on failure re-render with the
          // state it reports, like the toggle in Settings.
          void set("launchAtLogin", (event.target as HTMLInputElement).checked).catch(render);
        },
      });
      body = [
        h("div", { class: "welcome-icon", "aria-hidden": "true" }, featherIcon("feather-mark")),
        h("h1", {}, t("Welcome to Feather")),
        h("p", { class: "lead" }, t("Press a shortcut anywhere. Feather reads what is on your screen, writes a reply, and pastes it into the field you are typing in.")),
        h(
          "div",
          { class: "card onboarding-login" },
          h(
            "label",
            { class: "row toggle", for: "onboarding-launch-at-login" },
            h("span", { class: "label" }, t("Open Feather at login"), h("small", {}, t("Starts Feather in the background when you sign in to your computer."))),
            launchAtLogin,
          ),
        ),
      ];
    } else if (name === "connect") {
      body = [
        h("h1", {}, t("Connect a provider")),
        h("p", { class: "lead" }, t("Choose how Feather gets its replies, or continue and connect later in Settings.")),
        ...connection(true),
      ];
    } else {
      body = [
        h("h1", {}, t("Try it out")),
        h(
          "p",
          { class: "lead" },
          info.platform === "linux" && info.session === "wayland"
            ? t("Click the box below, then open Feather from its tray menu or your own shortcut. Say what you want, and Feather writes it here.")
            : t("Click the box below, then press {shortcut}. Say what you want, and Feather writes it here.", { shortcut }),
        ),
        ...(isConnected() ? [] : [footnote(t("Connect a provider in Settings to try it out."))]),
        h("div", { class: "card" }, sample),
        ...[shortcutNote()].filter((note): note is HTMLElement => note !== null),
        footnote(t("Nothing is captured until you press the shortcut, and the context is discarded when the panel closes.")),
      ];
    }

    const back = step > 0 ? h("button", { type: "button", onclick: go(step - 1) }, t("Back")) : h("span");
    // The guide can finish without a provider connected; Settings > Connection shows what is missing.
    const next = h(
      "button",
      { type: "button", class: "primary", onclick: last ? () => void finishOnboarding() : go(step + 1) },
      name === "welcome" ? t("Get Started") : last ? t("Finish") : t("Continue"),
    );
    wizardView.replaceChildren(
      h("div", { class: "onboarding-body" }, ...body),
      h(
        "footer",
        { class: "onboarding-footer" },
        back,
        h("span", { class: "secondary" }, t("Step {current} of {total}", { current: step + 1, total: STEPS.length })),
        next,
      ),
    );
    if (name === "try" && document.activeElement === document.body) sample.focus();
  }

  // MARK: Refreshing

  async function refreshCredentials(): Promise<void> {
    credentials = await invoke<Credentials>("credential_status");
    render();
    // The sidebar's Upgrade depends on the plan, so it is checked on every tab.
    if (settings.plusEnabled) loadAccount();
  }

  await listen("settings-changed", async () => {
    settings = await invoke<Settings>("get_settings");
    render();
  });
  // A reply for this window, such as the welcome guide's practice box, arrives here instead of
  // being pasted. Re-renders on focus can move the box, so fall back to it during the guide.
  await listen<string>("insert-text", ({ payload: text }) => {
    const active = document.activeElement;
    const field =
      active instanceof HTMLTextAreaElement || (active instanceof HTMLInputElement && active.type === "text")
        ? active
        : onboardingStep !== null && STEPS[onboardingStep] === "try"
          ? sample
          : null;
    if (!field) {
      void navigator.clipboard.writeText(text);
      return;
    }
    field.focus();
    field.setRangeText(text, field.selectionStart ?? field.value.length, field.selectionEnd ?? field.value.length, "end");
    field.dispatchEvent(new Event("input", { bubbles: true }));
  });
  // Plans change in the browser (checkout, the portal), so refresh when the window regains focus.
  // Replies settings changed on another computer arrive the same way, through "settings-changed".
  await getCurrentWindow().onFocusChanged(({ payload: focused }) => {
    if (!focused) return;
    void refreshCredentials();
    void invoke("sync_reply_settings");
  });

  render();
  if (settings.connection === "openCodeGo") loadModels();
  if (settings.connection === "openAI") loadOpenaiModels();
  if (settings.connection === "claude") loadClaudeModels();
  if (settings.plusEnabled) loadAccount();
}

function group(title: string | null, rows: HTMLElement[], foot: HTMLElement | null = null): HTMLElement {
  return h("section", { class: "group" }, title ? h("h2", {}, title) : null, h("div", { class: "card" }, ...rows), foot);
}

function row(label: string, control: Node): HTMLElement {
  return h("div", { class: "row" }, h("span", { class: "label" }, label), control);
}

function capabilityRow(title: string, detail: string, available: boolean): HTMLElement {
  return h(
    "div",
    { class: "row" },
    h("span", { class: "label" }, title, h("small", {}, detail)),
    h("span", { class: "status" }, h("span", { class: available ? "dot green" : "dot orange", "aria-hidden": "true" }), available ? t("Available") : t("Unavailable")),
  );
}

function badge(text: string): HTMLElement {
  return h("span", { class: "status" }, h("span", { class: "dot green", "aria-hidden": "true" }), text);
}

function footnote(text: string): HTMLElement {
  return h("p", { class: "footnote" }, text);
}

function error(text: string): HTMLElement {
  return h("p", { class: "footnote error-text", role: "alert" }, warningSign(), text);
}

/** Decorative: the message beside it says what is wrong. */
function warningSign(): HTMLElement {
  return h("span", { "aria-hidden": "true" }, "⚠ ");
}
