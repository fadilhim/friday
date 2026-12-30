// @ts-check
import { guardFrames, snapshotPage } from "./page.js";
import { BLOCKED, siteDenial, siteRules } from "./sites.js";

/**
 * Executes the F.R.I.D.A.Y driver's requests over chrome.debugger. Friday only touches (and only
 * attaches to) tabs it created and tabs those tabs open, and only reads or acts while the tab's
 * main frame is on a site that the rules of the request allow (see sites.js).
 *
 * Chrome detaches the debugger when another extension puts one of its own frames into the page.
 * Friday removes such frames from its tabs, attaches again, and repeats only steps that change
 * nothing.
 *
 * @typedef {{tabId?: number, url?: string, ref?: string, text?: string, submit?: boolean,
 *   direction?: "up" | "down", pages?: number}} Params
 * @typedef {import("./sites.js").SiteRules} SiteRules
 * @typedef {{id: number, method: string, params: Params, rules: SiteRules, deadline: number,
 *   acted?: boolean}} Request
 * @typedef {{frameId: string, loaderId: string, url: string}} Frame
 */

const HOST = "com.padollabs.friday";
const OWNED = "owned";
const GROUPS = "groups";
const SNAPSHOT_CHARS = 40_000;
const STALE = "stale ref: read the page again";

/** An error whose message is safe to return: it never carries page content or URLs. */
class Refusal extends Error {}

/** The debugger session ended under a command. */
class Detached extends Refusal {
  constructor(message = "the debugger was detached from the tab: read the page again") {
    super(message);
  }
}

/** Another extension's frame is still in the page. */
class Blocked extends Detached {
  constructor() {
    super(
      "another extension is blocking Friday on this page: turn that extension off for this site",
    );
  }
}

/** Friday gave the tab up while a request was using it. */
class Released extends Refusal {
  constructor() {
    super("Friday no longer owns this tab: debugging was cancelled or the tab closed");
  }
}

const sleep = (/** @type {number} */ ms) => new Promise((done) => setTimeout(done, ms));

// Ownership lives in session storage so it survives a service worker restart.

/** @type {Promise<Set<number>>} */
const owned = chrome.storage.session
  .get(OWNED)
  .then((stored) => new Set(/** @type {number[]} */ (stored[OWNED] ?? [])));

/** @type {Map<number, Promise<void>>} */
const attachments = new Map();
/** @type {Map<number, {token: string, objectId: string}>} */
const snapshots = new Map();
/** @type {Map<number, {type: string, message: string, url: string, dismissed: boolean}[]>} */
const dialogs = new Map();
/**
 * The latest main-frame document of each Friday tab. It comes from webNavigation, which keeps
 * reporting while the debugger is detached.
 *
 * @type {Map<number, {documentId?: string, loaded: boolean}>}
 */
const documents = new Map();

async function setOwned(/** @type {number} */ tabId, /** @type {boolean} */ value) {
  const tabs = await owned;
  if (value) tabs.add(tabId);
  else tabs.delete(tabId);
  await chrome.storage.session.set({ [OWNED]: [...tabs] });
}

/** Drops what was tied to the debugger session. */
function forget(/** @type {number} */ tabId) {
  attachments.delete(tabId);
  snapshots.delete(tabId);
}

async function release(/** @type {number} */ tabId) {
  forget(tabId);
  dialogs.delete(tabId);
  documents.delete(tabId);
  children.delete(tabId);
  await setOwned(tabId, false);
}

/** Grouping runs one tab at a time, so a window never gets two Friday groups. */
let grouping = Promise.resolve();

/**
 * Shows the user which tabs are Friday's: one group per window, reusing only groups Friday made.
 * It is cosmetic, so failures are ignored (a window may not support groups), and it never decides
 * ownership.
 */
function addToGroup(/** @type {number} */ tabId) {
  grouping = grouping
    .then(async () => {
      const { windowId } = await chrome.tabs.get(tabId);
      const stored = await chrome.storage.session.get(GROUPS);
      const groups = /** @type {Record<number, number>} */ (stored[GROUPS] ?? {});
      const made =
        windowId in groups
          ? await chrome.tabGroups.get(groups[windowId]).catch(() => undefined)
          : undefined;
      // Right before grouping: stop if the tab was released, or the user has moved or grouped it.
      const mine = await owned;
      const tab = await chrome.tabs.get(tabId);
      if (!mine.has(tabId) || tab.groupId !== -1 || tab.windowId !== windowId) return;
      // The user can move a group to another window: joining it there would move the tab too.
      if (made?.windowId === windowId) {
        await chrome.tabs.group({ tabIds: tabId, groupId: made.id });
        return;
      }
      const groupId = await chrome.tabs.group({ tabIds: tabId, createProperties: { windowId } });
      await chrome.tabGroups.update(groupId, { title: "Friday", color: "purple" });
      await chrome.storage.session.set({ [GROUPS]: { ...groups, [windowId]: groupId } });
    })
    .catch(() => {});
}

/** Starts using a tab: Friday's own, or one that a Friday tab opened. */
async function adopt(/** @type {number} */ tabId) {
  await setOwned(tabId, true);
  addToGroup(tabId);
  // A discarded tab would get a new id and lose its page.
  await chrome.tabs.update(tabId, { autoDiscardable: false });
}

// chrome.debugger

function debuggerError(/** @type {unknown} */ error) {
  const text = String(error);
  if (/different extension/i.test(text)) return new Blocked();
  if (/detached while handling|debugger is not attached/i.test(text)) return new Detached();
  return error;
}

/**
 * @param {number} tabId
 * @param {string} method
 * @param {object} [params]
 * @returns {Promise<any>}
 */
function cdp(tabId, method, params, timeoutMs = 10_000) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Refusal(`${method} timed out`)), timeoutMs);
    chrome.debugger
      .sendCommand({ tabId }, method, /** @type {Record<string, unknown>} */ (params))
      .then(resolve, (error) => reject(debuggerError(error)))
      .finally(() => clearTimeout(timer));
  });
}

/**
 * Runs the guard in the extension world, even when the debugger has been detached.
 * Only for tabs Friday owns, or owned until now.
 * @param {chrome.scripting.InjectionTarget} target
 * @param {"watch" | "stop" | "cancelClick"} action
 */
function runGuard(target, action = "watch") {
  const injected = chrome.scripting
    .executeScript({ target, func: guardFrames, args: [action], injectImmediately: true })
    // Blank and error pages cannot be scripted, and have nothing to remove.
    .catch(() => {});
  // A page blocked on a dialog never runs it.
  return Promise.race([injected, sleep(2000)]);
}

/** A debugger session with focus emulation, so a background tab renders and takes input. */
async function startSession(/** @type {number} */ tabId) {
  const mustOwn = async () => {
    if ((await owned).has(tabId)) return;
    // Released meanwhile, maybe by a cancel: do not keep a session that was just opened.
    await chrome.debugger.detach({ tabId }).catch(() => {});
    throw new Released();
  };
  for (let tries = 1; ; tries++) {
    await mustOwn();
    await runGuard({ tabId, allFrames: true });
    // Checked again right before attaching: a cancel may have released the tab meanwhile.
    await mustOwn();
    try {
      await chrome.debugger.attach({ tabId }, "1.3").catch((error) => {
        // A restarted service worker may still hold the session.
        if (!/already attached/i.test(String(error))) throw debuggerError(error);
      });
      await mustOwn();
      await cdp(tabId, "Page.enable");
      await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
      await mustOwn();
      return;
    } catch (error) {
      if (!(error instanceof Detached) || tries >= 5) throw error;
      await sleep(100);
    }
  }
}

/** Attaches once per tab. */
function attach(/** @type {number} */ tabId) {
  let pending = attachments.get(tabId);
  if (!pending) {
    const started = startSession(tabId);
    attachments.set(tabId, (pending = started));
    started.catch(() => {
      if (attachments.get(tabId) === started) attachments.delete(tabId);
    });
  }
  return pending;
}

/**
 * Runs a step that changes nothing in the page, again if the session ended under it.
 *
 * @template T
 * @param {number} tabId
 * @param {Request} request
 * @param {() => Promise<T>} step
 * @returns {Promise<T>}
 */
async function reading(tabId, request, step) {
  for (let tries = 1; ; tries++) {
    try {
      await attach(tabId);
      return await step();
    } catch (error) {
      if (!(error instanceof Detached) || Date.now() > request.deadline) throw error;
      if (tries >= 8) throw new Blocked();
      await sleep(100);
    }
  }
}

/** @returns {Promise<Frame>} the committed main frame */
async function mainFrame(/** @type {number} */ tabId) {
  const { frame } = (await cdp(tabId, "Page.getFrameTree")).frameTree;
  return {
    frameId: frame.id,
    loaderId: frame.loaderId,
    url: frame.url + (frame.urlFragment ?? ""),
  };
}

/**
 * Refuses a URL on a blocked or disallowed site, saying which but never naming it.
 *
 * @param {string | undefined} url
 * @param {SiteRules} rules
 * @param {string} subject
 */
function requireSite(url, rules, subject) {
  const denial = siteDenial(url, rules);
  if (denial) throw new Refusal(`policy denies ${subject} ${denial}`);
}

/** The site check that precedes every action and every return of page content. */
async function allowedFrame(/** @type {number} */ tabId, /** @type {SiteRules} */ rules) {
  const frame = await mainFrame(tabId);
  requireSite(frame.url, rules, "this tab: its site is");
  return frame;
}

/** Runs `fn` in a new isolated world of the main frame and returns its value. */
async function inPage(
  /** @type {number} */ tabId,
  /** @type {string} */ frameId,
  /** @type {Function} */ fn,
) {
  const { executionContextId } = await cdp(tabId, "Page.createIsolatedWorld", {
    frameId,
    worldName: "friday",
  });
  const { result } = await cdp(tabId, "Runtime.callFunctionOn", {
    functionDeclaration: fn.toString(),
    executionContextId,
    returnByValue: true,
  });
  return result.value;
}

/**
 * Calls a method of the tab's live snapshot. The object id dies with its document, so this cannot
 * reach a different page.
 *
 * @param {number} tabId
 * @param {string} objectId
 * @param {string} body Function body with `this` bound to the snapshot.
 * @param {unknown[]} args
 * @returns {Promise<any>}
 */
async function onSnapshot(tabId, objectId, body, ...args) {
  let response;
  try {
    response = await cdp(tabId, "Runtime.callFunctionOn", {
      objectId,
      functionDeclaration: `function(...args) { ${body} }`,
      arguments: args.map((value) => ({ value })),
      returnByValue: true,
    });
  } catch (error) {
    if (error instanceof Refusal) throw error;
    throw new Refusal(STALE);
  }
  if (response.exceptionDetails) throw new Refusal("the page could not be inspected");
  const value = response.result.value;
  if (value?.error) throw new Refusal(value.error);
  return value;
}

/** A method caller for the element behind `ref`, valid only for the latest snapshot. */
function element(/** @type {number} */ tabId, /** @type {string} */ ref) {
  const snapshot = snapshots.get(tabId);
  const [, token, index] = /^([^-]+)-(\d+)$/.exec(ref) ?? [];
  if (!snapshot || snapshot.token !== token) throw new Refusal(STALE);
  return (/** @type {string} */ method, /** @type {unknown[]} */ ...args) =>
    onSnapshot(
      tabId,
      snapshot.objectId,
      `return this.${method}(...args);`,
      Number(index),
      ...args,
    );
}

/** Waits for a navigation the action may have started, without requiring one. */
async function settle(/** @type {number} */ tabId) {
  await sleep(300);
  for (let tries = 0; tries < 50; tries++) {
    const tab = await chrome.tabs.get(tabId).catch(() => undefined);
    if (tab?.status !== "loading") return;
    await sleep(100);
  }
}

/** Where the tab is after an action. A disallowed site is reported without its URL or title. */
async function outcome(/** @type {number} */ tabId, /** @type {SiteRules} */ rules) {
  const left = (/** @type {string} */ url) => {
    const denial = siteDenial(url, rules);
    return denial && { tabId, leftAllowedSites: true, blocked: denial === BLOCKED || undefined };
  };
  const frame = await mainFrame(tabId);
  const gone = left(frame.url);
  if (gone) return gone;
  // A navigation can destroy the context mid-read; the action has still happened.
  const title = await inPage(tabId, frame.frameId, () => document.title).catch((error) => {
    if (error instanceof Detached) throw error;
    return undefined;
  });
  // The document can change while its title is read: check again before returning either.
  const after = await mainFrame(tabId);
  const goneSince = left(after.url);
  if (goneSince) return goneSince;
  return { tabId, url: after.url, title: after.loaderId === frame.loaderId ? title : undefined };
}

/** The outcome of an action, which may have closed its own tab, as popups do. */
async function after(/** @type {number} */ tabId, /** @type {Request} */ request) {
  if (!(await chrome.tabs.get(tabId).catch(() => undefined))) return { tabId, closed: true };
  return reading(tabId, request, () => outcome(tabId, request.rules));
}

/** Refuses to act once the caller has given up, so a queued action cannot run late. */
function checkDeadline(/** @type {Request} */ request) {
  if (Date.now() > request.deadline) throw new Refusal("the request expired before acting");
}

/** Called right before each state change, which from then on may have happened. */
function startAction(/** @type {Request} */ request) {
  checkDeadline(request);
  request.acted = true;
}

async function pressEnter(/** @type {number} */ tabId) {
  const key = { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 };
  await cdp(tabId, "Input.dispatchKeyEvent", { type: "keyDown", ...key, text: "\r" });
  await cdp(tabId, "Input.dispatchKeyEvent", { type: "keyUp", ...key });
}

// Tools

async function listTabs(/** @type {Request} */ { rules }) {
  const tabs = [];
  for (const tabId of [...(await owned)]) {
    const tab = await chrome.tabs.get(tabId).catch(() => undefined);
    if (!tab) await release(tabId);
    else if (siteDenial(tab.url, rules)) tabs.push({ tabId, allowed: false });
    else {
      // A loading tab can still carry the previous document's title.
      const title = tab.status === "complete" ? tab.title : undefined;
      tabs.push({ tabId, allowed: true, url: tab.url, title });
    }
  }
  return { tabs };
}

async function navigate(/** @type {Request} */ request) {
  const { params, rules } = request;
  const url = params.url ?? "";
  requireSite(url, rules, "this URL:");
  let tabId = params.tabId;
  const created = tabId === undefined;
  const cancelsBefore = cancels;
  if (tabId === undefined) {
    checkDeadline(request);
    const tab = await chrome.tabs.create({ url: "about:blank", active: false }).catch(() => {
      throw new Refusal("cannot open a tab: open a Chrome window first");
    });
    tabId = /** @type {number} */ (tab.id);
  }
  try {
    if (created) await adopt(tabId);
    // A cancel while the tab was being created could not release it yet.
    if (created && cancels !== cancelsBefore) throw new Released();
    await (created
      ? attach(tabId)
      : reading(tabId, request, () => allowedFrame(tabId, rules)));
    const previous = documents.get(tabId)?.documentId;
    startAction(request);
    snapshots.delete(tabId);
    let started;
    try {
      started = await cdp(tabId, "Page.navigate", { url }, 15_000);
    } catch (error) {
      // The new page can end the session before the reply does: the load signal decides.
      if (!(error instanceof Detached)) throw error;
    }
    if (started?.errorText) throw new Refusal(`navigation failed: ${started.errorText}`);
    // Without a loader id the navigation stayed in the same document.
    let loaded = !!started && !started.loaderId;
    for (const end = Date.now() + 10_000; !loaded && Date.now() < end; await sleep(50)) {
      const current = documents.get(tabId);
      loaded = !!current?.loaded && current.documentId !== previous;
    }
    if (!started && documents.get(tabId)?.documentId === previous) throw new Detached();
    const state = await after(tabId, request);
    if (!("url" in state)) {
      throw new Refusal(
        state.blocked
          ? "policy denies the result: the page reached a site blocked by --block-site"
          : "policy denies the result: the page left the allowed sites",
      );
    }
    return { ...state, loaded };
  } catch (error) {
    // Do not leave a tab behind that the caller has no id for.
    if (created) {
      await chrome.tabs.remove(tabId).catch(() => {});
      await release(tabId);
    }
    throw error;
  }
}

async function read(/** @type {number} */ tabId, /** @type {Request} */ request) {
  await settle(tabId);
  return reading(tabId, request, () => snapshot(tabId, request.rules));
}

/** Takes a new snapshot of the main frame; its refs replace the previous ones. */
async function snapshot(/** @type {number} */ tabId, /** @type {SiteRules} */ rules) {
  const frame = await allowedFrame(tabId, rules);
  const { executionContextId } = await cdp(tabId, "Page.createIsolatedWorld", {
    frameId: frame.frameId,
    worldName: "friday",
  });
  const token = crypto.randomUUID().slice(0, 8);
  const previous = snapshots.get(tabId);
  snapshots.delete(tabId);
  if (previous) {
    await cdp(tabId, "Runtime.releaseObject", { objectId: previous.objectId }).catch(() => {});
  }
  const { result, exceptionDetails } = await cdp(tabId, "Runtime.callFunctionOn", {
    functionDeclaration: snapshotPage.toString(),
    executionContextId,
    arguments: [{ value: token }, { value: SNAPSHOT_CHARS }],
  });
  if (exceptionDetails) throw new Refusal("the page could not be inspected");
  const content = await onSnapshot(tabId, result.objectId, "return this.result;");
  const after = await allowedFrame(tabId, rules);
  if (after.loaderId !== frame.loaderId || siteDenial(content.url, rules)) {
    throw new Refusal("the page changed while it was read: read it again");
  }
  snapshots.set(tabId, { token, objectId: result.objectId });
  return { tabId, ...content };
}

/**
 * Whether input at a viewport point would go into an embedded frame, whose site is not checked.
 * Asks Chrome, because the page's own hit test cannot see into closed shadow roots.
 *
 * @param {number} tabId
 * @param {Frame} frame The main frame.
 * @param {{x: number, y: number}} point
 */
async function hitsFrame(tabId, frame, { x, y }) {
  const { cssVisualViewport: view } = await cdp(tabId, "Page.getLayoutMetrics");
  const hit = await cdp(tabId, "DOM.getNodeForLocation", {
    x: Math.floor(x + view.pageX),
    y: Math.floor(y + view.pageY),
  });
  if (hit.frameId !== frame.frameId) return true;
  const { node } = await cdp(tabId, "DOM.describeNode", { backendNodeId: hit.backendNodeId });
  return /^(iframe|frame|object|embed)$/i.test(node.nodeName);
}

async function click(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, rules } = request;
  const frame = await allowedFrame(tabId, rules);
  const target = element(tabId, params.ref ?? "");
  const { x, y } = await target("point");
  const requireNoFrame = async (/** @type {{x: number, y: number}} */ at) => {
    if (await hitsFrame(tabId, frame, at)) {
      throw new Refusal("the click would land in an embedded frame, which Friday does not use");
    }
  };
  await requireNoFrame({ x, y });
  checkDeadline(request);
  await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  const documentId = documents.get(tabId)?.documentId;
  let url;
  try {
    // Hovering can change the layout, so hit test again right before pressing.
    const { newTab, ...point } = await target("point", true);
    await requireNoFrame(point);
    await allowedFrame(tabId, rules);
    children.delete(tabId);
    // Keep Command-click semantics for page handlers. Chrome's own default action would
    // raise the window on macOS even though the new tab itself stays inactive.
    const mouse = { ...point, button: "left", clickCount: 1, modifiers: newTab ? 4 : 0 };
    startAction(request);
    await cdp(tabId, "Input.dispatchMouseEvent", { type: "mousePressed", ...mouse, buttons: 1 });
    await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", ...mouse });
    if (newTab) url = await target("finishLink");
  } catch (error) {
    // The debugger may be gone. Disarm only in the document we clicked, if still there.
    await runGuard(documentId ? { tabId, documentIds: [documentId] } : { tabId }, "cancelClick");
    // A handler can cancel the link and navigate before finishLink runs. A detach or
    // Cancel invalidates the snapshot too, but also removes it from the map.
    const stale = error instanceof Refusal && error.message === STALE;
    if (!request.acted || !stale || !snapshots.has(tabId)) throw error;
    if ((await mainFrame(tabId)).loaderId === frame.loaderId) throw error;
  }
  if (url) {
    requireSite(url, rules, "this URL:");
    const { windowId } = await chrome.tabs.get(tabId);
    await allowedFrame(tabId, rules);
    if (!(await owned).has(tabId)) throw new Released();
    startAction(request);
    const tab = await chrome.tabs.create({ windowId, url, active: false });
    await adoptChild(tabId, /** @type {number} */ (tab.id));
  }
  await settle(tabId);
  const state = await after(tabId, request);
  return { clicked: true, openedTabId: children.get(tabId), ...state };
}

async function type(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, rules } = request;
  const text = params.text ?? "";
  await allowedFrame(tabId, rules);
  const target = element(tabId, params.ref ?? "");
  startAction(request);
  const { select } = await target("write", text, !!params.submit);
  if (!select) {
    await target("verify", text);
    if (params.submit) {
      await allowedFrame(tabId, rules);
      await target("focused");
      startAction(request);
      await pressEnter(tabId);
    }
  }
  await settle(tabId);
  const state = await after(tabId, request);
  return { typed: true, submitted: !!params.submit, ...state };
}

async function scroll(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, rules } = request;
  const position = (/** @type {Frame} */ frame) =>
    inPage(tabId, frame.frameId, () => Math.round(scrollY));
  const start = await reading(tabId, request, async () => {
    const frame = await allowedFrame(tabId, rules);
    const before = await position(frame);
    const { cssVisualViewport: view } = await cdp(tabId, "Page.getLayoutMetrics");
    // The center if possible, otherwise near an edge, but never over an embedded frame.
    for (const [left, top] of [[0.5, 0.5], [0.5, 0.05], [0.5, 0.95], [0.05, 0.5], [0.95, 0.5]]) {
      const point = { x: view.clientWidth * left, y: view.clientHeight * top };
      if (await hitsFrame(tabId, frame, point)) continue;
      await allowedFrame(tabId, rules);
      return { frame, before, point, height: view.clientHeight };
    }
    throw new Refusal("an embedded frame covers the page, and Friday does not scroll frames");
  });
  const distance = (params.pages ?? 1) * start.height;
  startAction(request);
  await cdp(tabId, "Input.dispatchMouseEvent", {
    type: "mouseWheel",
    ...start.point,
    deltaX: 0,
    deltaY: params.direction === "up" ? -distance : distance,
  });
  await sleep(500);
  const after = await reading(tabId, request, async () => {
    const value = await position(start.frame);
    // Checked after the read, so nothing from another document is returned.
    if ((await allowedFrame(tabId, rules)).loaderId !== start.frame.loaderId) {
      throw new Refusal("the page changed during the scroll: read it again");
    }
    return value;
  });
  // Positions of the document; a scroll area under the center can move while these do not.
  return { tabId, before: start.before, after };
}

async function screenshot(/** @type {number} */ tabId, /** @type {Request} */ request) {
  await settle(tabId);
  return reading(tabId, request, () => capture(tabId, request.rules));
}

async function capture(/** @type {number} */ tabId, /** @type {SiteRules} */ rules) {
  const frame = await allowedFrame(tabId, rules);
  const { cssVisualViewport: view } = await cdp(tabId, "Page.getLayoutMetrics");
  const ratio = await inPage(tabId, frame.frameId, () => devicePixelRatio);
  const { data } = await cdp(
    tabId,
    "Page.captureScreenshot",
    {
      format: "png",
      // One image pixel per CSS pixel keeps Retina captures small.
      clip: {
        x: view.pageX,
        y: view.pageY,
        width: view.clientWidth,
        height: view.clientHeight,
        scale: 1 / ratio,
      },
    },
    15_000,
  );
  if ((await allowedFrame(tabId, rules)).loaderId !== frame.loaderId) {
    throw new Refusal("the page changed during the screenshot: try again");
  }
  if (data.length > 12_000_000) throw new Refusal("the screenshot is too large");
  return { tabId, data };
}

async function close(/** @type {number} */ tabId, /** @type {Request} */ request) {
  // Attached, a beforeunload dialog is dismissed here instead of being shown to the user.
  await attach(tabId).catch(() => {});
  // A blocked tab can still be closed, but not one that a cancel gave back to the user.
  if (!(await owned).has(tabId)) throw new Released();
  startAction(request);
  await chrome.tabs.remove(tabId);
  await sleep(200);
  if (await chrome.tabs.get(tabId).catch(() => undefined)) {
    throw new Refusal("the page blocked closing the tab");
  }
  await release(tabId);
  return { tabId, closed: true };
}

const tabTools = { read, click, type, scroll, screenshot, close };

/**
 * One request at a time per tab: when the last queued one ends. Holds no results, which can be
 * whole screenshots.
 *
 * @type {Map<number, Promise<void>>}
 */
const queues = new Map();

/** @returns {Promise<object>} */
async function handle(/** @type {Request} */ request) {
  const { method, params, rules } = request;
  if (method === "ping") return {};
  if (!rules.allSites && !rules.sites.length) throw new Refusal("policy denies browser tools: no allowed sites");
  if (method === "tabs") return listTabs(request);
  const tabId = params.tabId;
  if (tabId === undefined) {
    if (method !== "navigate") throw new Refusal("missing tabId");
    return navigate(request);
  }
  const run = async () => {
    // It may have waited behind other requests for this tab.
    checkDeadline(request);
    if (!(await owned).has(tabId)) throw new Refusal("target not found: not a Friday tab");
    if (method === "navigate") return navigate(request);
    if (!Object.hasOwn(tabTools, method)) throw new Refusal("unknown browser method");
    if (method !== "close") await attach(tabId);
    return tabTools[/** @type {keyof typeof tabTools} */ (method)](tabId, request);
  };
  const next = (queues.get(tabId) ?? Promise.resolve()).then(run);
  const forgetQueue = () => {
    // A later request may already be waiting behind this one.
    if (queues.get(tabId) === ended) queues.delete(tabId);
  };
  const ended = next.then(forgetQueue, forgetQueue);
  queues.set(tabId, ended);
  return next;
}

/** Dialogs handled since the last reply, with text only from allowed sites. */
function takeDialogs(/** @type {number} */ tabId, /** @type {SiteRules} */ rules) {
  const seen = dialogs.get(tabId);
  dialogs.delete(tabId);
  return seen?.map(({ type, message, url, dismissed }) =>
    siteDenial(url, rules) ? { type, dismissed } : { type, message, dismissed },
  );
}

async function answer(/** @type {Request} */ request) {
  let reply;
  try {
    const result = await handle(request);
    const tabId = "tabId" in result ? /** @type {number} */ (result.tabId) : undefined;
    const seen = tabId === undefined ? undefined : takeDialogs(tabId, request.rules);
    reply = { id: request.id, ok: true, result: { ...result, dialogs: seen } };
  } catch (error) {
    // Chrome's own messages can name URLs.
    let message =
      error instanceof Refusal
        ? error.message
        : `browser operation failed: ${String(error).replace(/[a-z-]+:\/\/[^\s"']*/gi, "<url>")}`;
    // A lost session also takes the snapshot with it, which then reads as stale.
    const lost = error instanceof Detached || error instanceof Released || message === STALE;
    if (request.acted && (request.method === "click" || lost)) {
      message += ". The action may have happened: check the page before trying again";
    }
    const { tabId } = request.params;
    const seen = tabId === undefined ? undefined : takeDialogs(tabId, request.rules);
    if (seen) {
      const notes = seen.map(
        (d) => `${d.dismissed ? "dismissed" : "could not dismiss"} ${d.type} dialog`,
      );
      message += ` (${notes.join(", ")})`;
    }
    reply = { id: request.id, ok: false, error: message };
  }
  return reply;
}

// Events

chrome.debugger.onEvent.addListener((source, method, params) => {
  const tabId = source.tabId;
  if (tabId === undefined) return;
  const event = /** @type {any} */ (params);
  if (method === "Page.javascriptDialogOpening") {
    void dismissDialog(tabId, {
      type: event.type,
      message: String(event.message).slice(0, 200),
      url: event.url,
    });
  }
});

/**
 * Dismisses a dialog, never accepts it, and records it once Chrome has answered.
 *
 * @param {number} tabId
 * @param {{type: string, message: string, url: string}} dialog
 */
async function dismissDialog(tabId, dialog) {
  const dismissed = await cdp(tabId, "Page.handleJavaScriptDialog", { accept: false }).then(
    () => true,
    () => false,
  );
  // The tab may have closed or been released meanwhile.
  if (!(await owned).has(tabId)) return;
  dialogs.set(tabId, [...(dialogs.get(tabId) ?? []), { ...dialog, dismissed }].slice(-5));
}

/** How often the user pressed Cancel. */
let cancels = 0;

chrome.debugger.onDetach.addListener((source, reason) => {
  const tabId = source.tabId;
  if (tabId === undefined) return;
  // The user pressed Cancel on Chrome's banner, which stops all debugging.
  if (reason === "canceled_by_user") {
    cancels++;
    return void releaseAll();
  }
  // Another extension's frame, or the tab closing. Attach again at once, so that page dialogs are
  // dismissed for all but a moment. startSession() does nothing for a tab Friday does not own.
  forget(tabId);
  attach(tabId).catch(() => {});
});

/** Gives up every tab Friday owns right now: ends their sessions and stops removing frames. */
async function releaseAll() {
  for (const tabId of [...(await owned)]) {
    void release(tabId).then(async () => {
      await chrome.debugger.detach({ tabId }).catch(() => {});
      await runGuard({ tabId, allFrames: true }, "stop");
    });
  }
}

chrome.webNavigation.onCommitted.addListener(async ({ tabId, frameId, documentId, url }) => {
  if (!(await owned).has(tabId)) return;
  if (frameId === 0 && /^https?:/.test(url)) documents.set(tabId, { documentId, loaded: false });
  // As early as possible on each new document. A main frame restored from the back/forward cache
  // brings its subframes back without events of their own.
  void runGuard(frameId === 0 ? { tabId, allFrames: true } : { tabId, frameIds: [frameId] });
});

chrome.webNavigation.onCompleted.addListener(({ tabId, frameId, documentId }) => {
  const current = documents.get(tabId);
  if (frameId === 0 && current?.documentId === documentId) current.loaded = true;
});

/** The latest tab each Friday tab opened. @type {Map<number, number>} */
const children = new Map();

/*
 * Chrome names the real opener here, unlike tabs.Tab.openerTabId. Registered at top level, so it
 * wakes a stopped service worker, and ownership is loaded from session storage before deciding.
 */
chrome.webNavigation.onCreatedNavigationTarget.addListener(({ sourceTabId, tabId }) =>
  adoptChild(sourceTabId, tabId),
);

async function adoptChild(/** @type {number} */ sourceTabId, /** @type {number} */ tabId) {
  if (!(await owned).has(sourceTabId)) return;
  await adopt(tabId);
  children.set(sourceTabId, tabId);
  // Dismiss its dialogs without making the opener wait for the new session.
  void attach(tabId).catch(() => {});
}

chrome.tabs.onRemoved.addListener((tabId) => void release(tabId));

chrome.tabs.onReplaced.addListener(async (added, removed) => {
  if (!(await owned).has(removed)) return;
  await release(removed);
  await adopt(added);
});

// Native messaging

/** @type {chrome.runtime.Port | null} */
let port = null;

function connect() {
  if (port) return;
  const next = chrome.runtime.connectNative(HOST);
  port = next;
  next.onMessage.addListener(async (message) => {
    if (typeof message.id !== "number") return console.warn("F.R.I.D.A.Y:", message.error);
    const reply = await answer({ ...message, rules: siteRules(message) });
    if (port === next) next.postMessage(reply);
  });
  next.onDisconnect.addListener(() => {
    console.warn("F.R.I.D.A.Y host disconnected:", chrome.runtime.lastError?.message);
    if (port === next) port = null;
  });
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
// Periodic, so a disconnect or a stopped service worker is always followed by a reconnect.
chrome.alarms.create("reconnect", { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener(connect);
connect();
