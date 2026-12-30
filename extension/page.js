// @ts-check

/**
 * Runs inside an isolated world of the page, so page scripts cannot replace the DOM methods it
 * uses. It is serialized with toString(), so it must not reference anything outside itself.
 *
 * Returns a snapshot object that stays in the page: `result` is the text tree, and the methods
 * act on the elements behind its refs. Navigation destroys the object, so old refs fail closed.
 * Methods report a refusal as `{error}`.
 *
 * @param {string} token Prefix of this snapshot's refs.
 * @param {number} maxChars Size bound of the text tree.
 */
export function snapshotPage(token, maxChars) {
  /** @type {Element[]} */
  const refs = [];
  /** @type {string[]} */
  const lines = [];
  let size = 0;
  let nodes = 0;
  let truncated = false;

  const squash = (/** @type {string | null | undefined} */ text, max = 200) => {
    const clean = (text ?? "").replace(/\s+/g, " ").trim();
    return clean.length > max ? `${clean.slice(0, max)}…` : clean;
  };

  const emit = (/** @type {number} */ depth, /** @type {string} */ line) => {
    if (truncated) return;
    const text = "  ".repeat(Math.min(depth, 12)) + line;
    if (size + text.length > maxChars) {
      truncated = true;
      return;
    }
    size += text.length + 1;
    lines.push(text);
  };

  /** Password inputs, and fields that are masked or hold a password while shown as text. */
  const isSecret = (/** @type {Element} */ el) =>
    (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) &&
    (el.type === "password" ||
      /password/i.test(el.getAttribute("autocomplete") ?? "") ||
      (getComputedStyle(el).getPropertyValue("-webkit-text-security") || "none") !== "none");

  const editableRoot = (/** @type {Element} */ el) =>
    el instanceof HTMLElement &&
    el.isContentEditable &&
    !(el.parentElement && el.parentElement.isContentEditable);

  const roleOf = (/** @type {Element} */ el) => {
    const explicit = el.getAttribute("role");
    if (el instanceof HTMLInputElement) {
      if (["button", "submit", "reset", "image"].includes(el.type)) return "button";
      if (el.type === "checkbox" || el.type === "radio") return explicit || el.type;
      if (isSecret(el)) return "password";
      return explicit || "textbox";
    }
    if (explicit) return explicit;
    if (el instanceof HTMLTextAreaElement || editableRoot(el)) return "textbox";
    if (el instanceof HTMLSelectElement) return "select";
    if (el instanceof HTMLAnchorElement && el.href) return "link";
    if (el instanceof HTMLButtonElement || el.localName === "summary") return "button";
    return "clickable";
  };

  const isInteractive = (/** @type {Element} */ el) =>
    el.matches(
      "a[href],button,input:not([type=hidden]),select,textarea,summary,[onclick],[tabindex]:not([tabindex='-1'])," +
        "[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem]," +
        "[role=option],[role=switch],[role=textbox],[role=combobox],[role=searchbox]",
    ) || editableRoot(el);

  /** Controls whose content is their name or value, so their subtree is not listed again. */
  const isLeaf = (/** @type {Element} */ el) =>
    el.matches("input,textarea,select") ||
    !["clickable", "dialog", "grid", "listbox", "tablist", "menu"].includes(roleOf(el));

  /** A label's own words, without the content of the control it wraps. */
  const labelText = (/** @type {Element} */ label, /** @type {Element} */ control) =>
    Array.from(label.childNodes)
      .filter((node) => !(node instanceof Element && node.contains(control)))
      .map((node) => node.textContent)
      .join(" ");

  const nameOf = (/** @type {Element} */ el) => {
    const root = /** @type {Document | ShadowRoot} */ (el.getRootNode());
    const labelledBy = (el.getAttribute("aria-labelledby") ?? "")
      .split(/\s+/)
      .map((id) => (id ? root.getElementById(id)?.textContent : ""))
      .join(" ");
    const labels = /** @type {HTMLInputElement} */ (el).labels;
    const isField =
      el instanceof HTMLInputElement ||
      el instanceof HTMLTextAreaElement ||
      el instanceof HTMLSelectElement;
    const buttonValue =
      el instanceof HTMLInputElement && ["button", "submit", "reset"].includes(el.type)
        ? el.value
        : "";
    const content =
      isField || editableRoot(el) || !(el instanceof HTMLElement) ? "" : el.innerText;
    return squash(
      el.getAttribute("aria-label") ||
        labelledBy.trim() ||
        (labels?.length ? Array.from(labels, (label) => labelText(label, el)).join(" ").trim() : "") ||
        buttonValue ||
        content ||
        el.querySelector("img[alt]")?.getAttribute("alt") ||
        el.getAttribute("alt") ||
        el.getAttribute("placeholder") ||
        el.getAttribute("title") ||
        el.getAttribute("name"),
      120,
    );
  };

  const describe = (/** @type {Element} */ el) => {
    const role = roleOf(el);
    const parts = [role, JSON.stringify(nameOf(el))];
    if (!isSecret(el)) {
      if (el instanceof HTMLInputElement && role !== "button") {
        if (el.type === "checkbox" || el.type === "radio") {
          parts.push(el.checked ? "checked" : "unchecked");
        } else if (el.type !== "file") {
          parts.push(`value=${JSON.stringify(squash(el.value))}`);
        }
      } else if (el instanceof HTMLTextAreaElement) {
        parts.push(`value=${JSON.stringify(squash(el.value))}`);
      } else if (el instanceof HTMLSelectElement) {
        const options = Array.from(el.options, (option) => squash(option.label, 60));
        parts.push(
          `value=${JSON.stringify(squash(el.selectedOptions[0]?.label))}`,
          `options=${JSON.stringify(options.slice(0, 30))}`,
        );
      } else if (editableRoot(el)) {
        parts.push(`value=${JSON.stringify(squash(/** @type {HTMLElement} */ (el).innerText))}`);
      }
    }
    if (el instanceof HTMLAnchorElement && el.href) parts.push(`href=${squash(el.href, 150)}`);
    if (el.matches(":disabled") || el.getAttribute("aria-disabled") === "true") {
      parts.push("disabled");
    }
    parts.push(`[ref=${token}-${refs.push(el) - 1}]`);
    return parts.join(" ");
  };

  /** @returns {Iterable<Node>} children in the flattened tree, including open shadow roots */
  const childrenOf = (/** @type {Element} */ el) => {
    if (el.shadowRoot) return el.shadowRoot.childNodes;
    if (el instanceof HTMLSlotElement && el.assignedNodes().length) return el.assignedNodes();
    return el.childNodes;
  };

  const walk = (
    /** @type {Node} */ node,
    /** @type {number} */ depth,
    /** @type {boolean} */ shown,
  ) => {
    if (truncated) return;
    if (++nodes > 20000) {
      truncated = true;
      return;
    }
    if (node.nodeType === Node.TEXT_NODE) {
      const text = squash(node.textContent, 500);
      if (text && shown) emit(depth, `text ${JSON.stringify(text)}`);
      return;
    }
    if (!(node instanceof Element)) return;
    const tag = node.localName;
    if (["script", "style", "noscript", "template", "head"].includes(tag)) return;
    const style = getComputedStyle(node);
    if (style.display === "none") return;
    const visible = style.visibility === "visible";
    if (["iframe", "frame", "object", "embed"].includes(tag)) {
      if (visible) emit(depth, "iframe (content omitted)");
      return;
    }
    if (tag === "svg" || tag === "img") {
      const alt = squash(node.getAttribute("aria-label") || node.getAttribute("alt"), 120);
      if (visible && isInteractive(node)) emit(depth, describe(node));
      else if (visible && alt) emit(depth, `img ${JSON.stringify(alt)}`);
      return;
    }
    let inner = depth;
    if (visible && isInteractive(node)) {
      emit(depth, describe(node));
      if (isLeaf(node)) return;
      inner++;
    } else if (visible && /^h[1-6]$/.test(tag)) {
      emit(depth, `heading level=${tag[1]}`);
      inner++;
    }
    for (const child of childrenOf(node)) walk(child, inner, visible);
  };

  if (document.documentElement) walk(document.documentElement, 0, true);

  /** Parent in the flattened tree. @returns {Element | null} */
  const parentOf = (/** @type {Element} */ el) => {
    if (el.assignedSlot) return el.assignedSlot;
    if (el.parentElement) return el.parentElement;
    const root = el.getRootNode();
    return root instanceof ShadowRoot ? root.host : null;
  };

  const contains = (/** @type {Element} */ outer, /** @type {Element | null} */ inner) => {
    for (let node = inner; node; node = parentOf(node)) if (node === outer) return true;
    return false;
  };

  const deepActiveElement = () => {
    let active = document.activeElement;
    while (active?.shadowRoot?.activeElement) active = active.shadowRoot.activeElement;
    return active;
  };

  const href = location.href;

  /** The target=_blank link at the hit point, including links in open shadow roots. */
  const blankLink = (/** @type {Element | null} */ hit) => {
    let node = hit;
    while (node && !(node instanceof HTMLAnchorElement && node.href)) node = parentOf(node);
    if (!(node instanceof HTMLAnchorElement)) return;
    const target = node.target || document.querySelector("base[target]")?.getAttribute("target");
    if (
      target?.toLowerCase() === "_blank" &&
      /^https?:$/.test(node.protocol) &&
      !node.hasAttribute("download")
    ) {
      return node;
    }
  };

  /** Leave the trusted click to the page, replacing only Chrome's default navigation. */
  const interceptLink = (/** @type {HTMLAnchorElement} */ link) => {
    /** @type {string | undefined} */
    let url;
    const listeners = new AbortController();
    const { signal } = listeners;
    const stop = () => listeners.abort();
    window.addEventListener("friday:cancel-click", stop, { capture: true, signal });
    window.addEventListener("pagehide", stop, { capture: true, signal });
    const capture = (/** @type {MouseEvent} */ event) => {
      if (!event.isTrusted || !event.metaKey || !event.composedPath().includes(link)) return;
      window.removeEventListener("click", capture, true);
      // Follow both phases to the last node reached, after the page's own handlers there.
      const finish = (/** @type {Event} */ e) => {
        if (e !== event || (!e.cancelBubble && e.currentTarget !== window)) return;
        stop();
        if (e.defaultPrevented || !e.cancelable) return;
        e.preventDefault();
        url = link.href;
      };
      if (event.cancelBubble) return finish(event);
      for (const node of event.composedPath()) {
        node.addEventListener("click", finish, { signal, capture: true });
        node.addEventListener("click", finish, { signal });
      }
    };
    window.addEventListener("click", capture, { capture: true, signal });
    return () => {
      stop();
      return url;
    };
  };
  /** @type {ReturnType<typeof interceptLink> | undefined} */
  let finishLink;

  /** The live element behind ref number `index`, or why it cannot be used. */
  const resolve = (/** @type {number} */ index) => {
    const el = refs[index];
    if (location.href !== href || !el) return { error: "stale ref: read the page again" };
    if (!el.isConnected) return { error: "the element is gone: read the page again" };
    el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
    if (!el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) {
      return { error: "the element is not visible" };
    }
    let inert = false;
    for (let node = /** @type {Element | null} */ (el); node; node = parentOf(node)) {
      inert ||= node.hasAttribute("inert") || node.getAttribute("aria-disabled") === "true";
    }
    if (inert || el.matches(":disabled")) return { error: "the element is disabled" };
    return { el };
  };

  /** The element, when it is a text field Friday may write to. */
  const field = (/** @type {number} */ index) => {
    const { el, error } = resolve(index);
    if (!el) return { error };
    if (isSecret(el)) return { error: "Friday does not type into password fields" };
    const textInput =
      el instanceof HTMLTextAreaElement ||
      (el instanceof HTMLInputElement &&
        ["text", "search", "email", "url", "tel", "number"].includes(el.type));
    if (!textInput && !editableRoot(el) && !(el instanceof HTMLSelectElement)) {
      return { error: "the element is not a text field or select" };
    }
    if (/** @type {HTMLInputElement} */ (el).readOnly) return { error: "the field is read-only" };
    return { el: /** @type {HTMLElement} */ (el) };
  };

  return {
    result: { url: href, title: document.title, snapshot: lines.join("\n"), truncated },

    /**
     * The click point of a ref, only if a hit test there lands on the element. `newTab` says the
     * click would follow a target=_blank link.
     */
    point(/** @type {number} */ index, intercept = false) {
      const { el, error } = resolve(index);
      if (!el) return { error };
      const rect = el.getClientRects()[0];
      if (!rect || rect.width <= 0 || rect.height <= 0) {
        return { error: "the element is not visible" };
      }
      const x = (Math.max(rect.left, 0) + Math.min(rect.right, innerWidth)) / 2;
      const y = (Math.max(rect.top, 0) + Math.min(rect.bottom, innerHeight)) / 2;
      let hit = document.elementFromPoint(x, y);
      while (hit?.shadowRoot) {
        const inner = hit.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === hit) break;
        hit = inner;
      }
      const viaLabel = hit?.closest("label")?.control === el;
      if (!contains(el, hit) && !viaLabel) {
        return { error: "the element is covered by another element or off screen" };
      }
      const link = blankLink(hit);
      if (intercept && link) finishLink = interceptLink(link);
      return { x, y, newTab: !!link };
    },

    finishLink() {
      return finishLink?.();
    },

    /**
     * Checks, focuses, selects and writes in one synchronous call, so the page cannot move focus to
     * another field in between. A select gets the one option whose label or value is `text`.
     */
    write(
      /** @type {number} */ index,
      /** @type {string} */ text,
      /** @type {boolean} */ submit,
    ) {
      const { el, error } = field(index);
      if (!el) return { error };
      el.focus();
      if (el instanceof HTMLSelectElement) {
        if (submit) return { error: "submit is not supported for a select" };
        // :disabled also covers an option in a disabled optgroup, which option.disabled does not.
        const matches = Array.from(el.options).filter(
          (option) =>
            !option.matches(":disabled") && (option.label === text || option.value === text),
        );
        if (matches.length !== 1) return { error: `${matches.length} options match the text` };
        matches[0].selected = true;
        el.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
        if (!matches[0].selected) return { error: "the page did not keep the selection" };
        return { select: true };
      }
      if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement) {
        el.select();
      } else {
        const range = document.createRange();
        range.selectNodeContents(el);
        const selection = getSelection();
        selection?.removeAllRanges();
        selection?.addRange(range);
      }
      // The page's focus handlers ran: check the field again right before writing.
      const again = field(index);
      if (!again.el) return again;
      if (deepActiveElement() !== el) return { error: "cannot focus the field" };
      document.execCommand(text ? "insertText" : "delete", false, text);
      return { select: false };
    },

    /** Reads the field back after typing. The value itself is not returned. */
    verify(/** @type {number} */ index, /** @type {string} */ text) {
      const el = refs[index];
      if (!(el instanceof HTMLElement) || !el.isConnected) {
        return { error: "the field disappeared while typing: read the page again" };
      }
      const clean = (/** @type {string} */ value) =>
        value.replace(/\r\n?/g, "\n").replace(/\u00a0/g, " ").replace(/\n$/, "");
      const plain = el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement;
      // innerText counts line breaks between blocks differently from the typed text.
      const lines = (/** @type {string} */ value) =>
        plain ? clean(value) : clean(value.replace(/[\r\n]+/g, "\n"));
      return lines(plain ? el.value : el.innerText) === lines(text)
        ? {}
        : { error: "the field does not contain the typed text" };
    },

    /** Whether Enter would still go to this field. */
    focused(/** @type {number} */ index) {
      const el = refs[index];
      return el && deepActiveElement() === el && !isSecret(el)
        ? {}
        : { error: "typed, but not submitted: the field lost focus" };
    },
  };
}

/**
 * Runs in an isolated world of a Friday tab. Removes other extensions' frames, also in open and
 * closed shadow roots, now and as they are added: Chrome refuses to debug a page that has one.
 * Returns nothing. Serialized with toString(), like snapshotPage.
 *
 * @param {"watch" | "stop" | "cancelClick"} action
 */
export function guardFrames(action) {
  // Signal the debugger's isolated world even when Cancel has already detached it.
  if (action !== "watch" && window === top) window.dispatchEvent(new Event("friday:cancel-click"));
  if (action === "cancelClick") return;
  const world = /** @type {{fridayFrames?: {watch: () => void, stop: () => void}}} */ (
    /** @type {unknown} */ (globalThis)
  );
  if (!world.fridayFrames && action === "watch") {
    const ours = chrome.runtime.getURL("");
    // Bounds a fight with an extension that puts its frame back every time.
    let removals = 0;

    const check = (/** @type {Element} */ el) => {
      if (/^(iframe|frame|embed|object)$/.test(el.localName)) {
        // The resolved URL.
        const url = String(Reflect.get(el, el.localName === "object" ? "data" : "src"));
        if (url.startsWith("chrome-extension://") && !url.startsWith(ours)) {
          if (++removals <= 50) el.remove();
          return;
        }
      }
      const shadow = el instanceof HTMLElement && chrome.dom.openOrClosedShadowRoot(el);
      if (shadow) watch(shadow);
    };

    const scan = (/** @type {Node} */ node) => {
      if (node instanceof Element) check(node);
      if (
        node instanceof Element ||
        node instanceof Document ||
        node instanceof DocumentFragment
      ) {
        node.querySelectorAll("*").forEach(check);
      }
    };

    const observer = new MutationObserver((records) => {
      for (const { type, target, addedNodes } of records) {
        if (type === "attributes") check(/** @type {Element} */ (target));
        else addedNodes.forEach(scan);
      }
    });

    const watch = (/** @type {Node} */ root) => {
      observer.observe(root, { subtree: true, childList: true, attributeFilter: ["src", "data"] });
      scan(root);
    };

    // A document kept in the back/forward cache must not come back guarding, as Friday may have lost
    // the tab by then. The guard is injected again if the tab is still Friday's.
    addEventListener("pagehide", () => world.fridayFrames?.stop(), { capture: true, once: true });

    world.fridayFrames = {
      // A full scan again: shadow roots attached after their host was seen are found here.
      watch: () => watch(document),
      stop: () => {
        observer.disconnect();
        delete world.fridayFrames;
      },
    };
  }
  if (action === "stop") world.fridayFrames?.stop();
  else world.fridayFrames?.watch();
}
