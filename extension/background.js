// @ts-check
import { snapshotPage } from "./page.js";

/**
 * Executes the F.R.I.D.A.Y driver's requests over chrome.debugger. Friday only touches (and only
 * attaches to) tabs it created and tabs those tabs open, and only reads or acts while the tab's
 * main frame is on one of the origins that came with the request.
 *
 * @typedef {{tabId?: number, url?: string, ref?: string, text?: string, submit?: boolean,
 *   direction?: "up" | "down", pages?: number}} Params
 * @typedef {{id: number, method: string, params: Params, sites: string[], deadline: number}} Request
 * @typedef {{frameId: string, loaderId: string, url: string}} Frame
 */

const HOST = "com.padollabs.friday";
const OWNED = "owned";
const SNAPSHOT_CHARS = 40_000;
const STALE = "stale ref: read the page again";

/** An error whose message is safe to return: it never carries page content or URLs. */
class Refusal extends Error {}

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
/** @type {Map<number, {type: string, message: string, url: string}[]>} */
const dialogs = new Map();
/** Loader ids that reached their load event, per tab. @type {Map<number, Set<string>>} */
const loads = new Map();

async function setOwned(/** @type {number} */ tabId, /** @type {boolean} */ value) {
  const tabs = await owned;
  if (value) tabs.add(tabId);
  else tabs.delete(tabId);
  await chrome.storage.session.set({ [OWNED]: [...tabs] });
}

function forget(/** @type {number} */ tabId) {
  attachments.delete(tabId);
  snapshots.delete(tabId);
  loads.delete(tabId);
  children.delete(tabId);
}

async function release(/** @type {number} */ tabId) {
  forget(tabId);
  dialogs.delete(tabId);
  await setOwned(tabId, false);
}

/** Starts using a tab: Friday's own, or one that a Friday tab opened. */
async function adopt(/** @type {number} */ tabId) {
  await setOwned(tabId, true);
  // A discarded tab would get a new id and lose its page.
  await chrome.tabs.update(tabId, { autoDiscardable: false });
}

// chrome.debugger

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
      .then(resolve, reject)
      .finally(() => clearTimeout(timer));
  });
}

/** Attaches once per tab, with focus emulation so a background tab renders and takes input. */
function attach(/** @type {number} */ tabId) {
  let pending = attachments.get(tabId);
  if (!pending) {
    pending = (async () => {
      try {
        await chrome.debugger.attach({ tabId }, "1.3");
      } catch (error) {
        // A restarted service worker may still hold the session.
        if (!/already attached/i.test(String(error))) throw error;
      }
      await cdp(tabId, "Page.enable");
      await cdp(tabId, "Page.setLifecycleEventsEnabled", { enabled: true });
      await cdp(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true });
    })();
    attachments.set(tabId, pending);
    pending.catch(() => attachments.delete(tabId));
  }
  return pending;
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

function isAllowed(/** @type {string | undefined} */ url, /** @type {string[]} */ sites) {
  if (!url || !/^https?:/i.test(url) || !URL.canParse(url)) return false;
  return sites.includes(new URL(url).origin);
}

/** The origin check that precedes every action and every return of page content. */
async function allowedFrame(/** @type {number} */ tabId, /** @type {string[]} */ sites) {
  const frame = await mainFrame(tabId);
  if (!isAllowed(frame.url, sites)) {
    throw new Refusal("policy denies this tab: its site is not in --allow-site");
  }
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
  const [token, index] = ref.split("-");
  if (!snapshot || snapshot.token !== token || !/^\d+$/.test(index ?? "")) throw new Refusal(STALE);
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
async function outcome(/** @type {number} */ tabId, /** @type {string[]} */ sites) {
  // A popup can close itself; the action still happened.
  if (!(await chrome.tabs.get(tabId).catch(() => undefined))) return { tabId, closed: true };
  const frame = await mainFrame(tabId);
  if (!isAllowed(frame.url, sites)) return { tabId, leftAllowedSites: true };
  // A navigation can destroy the context mid-read; the action has still happened.
  const title = await inPage(tabId, frame.frameId, () => document.title).catch(() => undefined);
  // The document can change while its title is read: check again before returning either.
  const after = await mainFrame(tabId);
  if (!isAllowed(after.url, sites)) return { tabId, leftAllowedSites: true };
  return { tabId, url: after.url, title: after.loaderId === frame.loaderId ? title : undefined };
}

/** Refuses to act once the caller has given up, so a queued action cannot run late. */
function checkDeadline(/** @type {Request} */ request) {
  if (Date.now() > request.deadline) throw new Refusal("the request expired before acting");
}

async function pressEnter(/** @type {number} */ tabId) {
  const key = { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13 };
  await cdp(tabId, "Input.dispatchKeyEvent", { type: "keyDown", ...key, text: "\r" });
  await cdp(tabId, "Input.dispatchKeyEvent", { type: "keyUp", ...key });
}

// Tools

async function listTabs(/** @type {Request} */ { sites }) {
  const tabs = [];
  for (const tabId of [...(await owned)]) {
    const tab = await chrome.tabs.get(tabId).catch(() => undefined);
    if (!tab) await release(tabId);
    else if (!isAllowed(tab.url, sites)) tabs.push({ tabId, allowed: false });
    else {
      // A loading tab can still carry the previous document's title.
      const title = tab.status === "complete" ? tab.title : undefined;
      tabs.push({ tabId, allowed: true, url: tab.url, title });
    }
  }
  return { tabs };
}

async function navigate(/** @type {Request} */ request) {
  const { params, sites } = request;
  const url = params.url ?? "";
  if (!isAllowed(url, sites)) throw new Refusal("policy denies this URL: not in --allow-site");
  let tabId = params.tabId;
  const created = tabId === undefined;
  if (tabId === undefined) {
    checkDeadline(request);
    const tab = await chrome.tabs.create({ url: "about:blank", active: false }).catch(() => {
      throw new Refusal("cannot open a tab: open a Chrome window first");
    });
    tabId = /** @type {number} */ (tab.id);
    await adopt(tabId);
  }
  try {
    await attach(tabId);
    const before = created ? await mainFrame(tabId) : await allowedFrame(tabId, sites);
    checkDeadline(request);
    snapshots.delete(tabId);
    const started = await cdp(tabId, "Page.navigate", { url }, 15_000);
    if (started.errorText) throw new Refusal(`navigation failed: ${started.errorText}`);
    // Without a loader id the navigation stayed in the same document.
    let loaded = !started.loaderId;
    for (const end = Date.now() + 10_000; !loaded && Date.now() < end; await sleep(50)) {
      const { loaderId } = await mainFrame(tabId);
      loaded = loaderId !== before.loaderId && !!loads.get(tabId)?.has(loaderId);
    }
    const state = await outcome(tabId, sites);
    if (!("url" in state)) {
      throw new Refusal("policy denies the result: the page left the allowed sites");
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

async function read(/** @type {number} */ tabId, /** @type {Request} */ { sites }) {
  await settle(tabId);
  const frame = await allowedFrame(tabId, sites);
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
  const { result } = await cdp(tabId, "Runtime.callFunctionOn", {
    functionDeclaration: snapshotPage.toString(),
    executionContextId,
    arguments: [{ value: token }, { value: SNAPSHOT_CHARS }],
  });
  const content = await onSnapshot(tabId, result.objectId, "return this.result;");
  const after = await allowedFrame(tabId, sites);
  if (after.loaderId !== frame.loaderId || !isAllowed(content.url, sites)) {
    throw new Refusal("the page changed while it was read: read it again");
  }
  snapshots.set(tabId, { token, objectId: result.objectId });
  return { tabId, ...content };
}

async function click(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, sites } = request;
  await allowedFrame(tabId, sites);
  const target = element(tabId, params.ref ?? "");
  const { x, y } = await target("point");
  checkDeadline(request);
  await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
  // Hovering can change the layout, so hit test again right before pressing.
  const { newTab, ...point } = await target("point");
  await allowedFrame(tabId, sites);
  checkDeadline(request);
  children.delete(tabId);
  // A Command-click (DevTools modifier 4) opens a target=_blank link in a background tab.
  const mouse = { ...point, button: "left", clickCount: 1, modifiers: newTab ? 4 : 0 };
  await cdp(tabId, "Input.dispatchMouseEvent", { type: "mousePressed", ...mouse, buttons: 1 });
  await cdp(tabId, "Input.dispatchMouseEvent", { type: "mouseReleased", ...mouse });
  await settle(tabId);
  return { clicked: true, openedTabId: children.get(tabId), ...(await outcome(tabId, sites)) };
}

async function type(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, sites } = request;
  const text = params.text ?? "";
  await allowedFrame(tabId, sites);
  const target = element(tabId, params.ref ?? "");
  checkDeadline(request);
  const { select } = await target("write", text, !!params.submit);
  if (!select) {
    await target("verify", text);
    if (params.submit) {
      await allowedFrame(tabId, sites);
      await target("focused");
      checkDeadline(request);
      await pressEnter(tabId);
    }
  }
  await settle(tabId);
  return { typed: true, submitted: !!params.submit, ...(await outcome(tabId, sites)) };
}

async function scroll(/** @type {number} */ tabId, /** @type {Request} */ request) {
  const { params, sites } = request;
  const frame = await allowedFrame(tabId, sites);
  const position = () => inPage(tabId, frame.frameId, () => Math.round(scrollY));
  const before = await position();
  const { cssVisualViewport: view } = await cdp(tabId, "Page.getLayoutMetrics");
  const distance = (params.pages ?? 1) * view.clientHeight;
  await allowedFrame(tabId, sites);
  checkDeadline(request);
  await cdp(tabId, "Input.dispatchMouseEvent", {
    type: "mouseWheel",
    x: view.clientWidth / 2,
    y: view.clientHeight / 2,
    deltaX: 0,
    deltaY: params.direction === "up" ? -distance : distance,
  });
  await sleep(500);
  const after = await position();
  // Checked after the read, so nothing from another document is returned.
  if ((await allowedFrame(tabId, sites)).loaderId !== frame.loaderId) {
    throw new Refusal("the page changed during the scroll: read it again");
  }
  // Positions of the document; a scroll area under the center can move while these do not.
  return { tabId, before, after };
}

async function screenshot(/** @type {number} */ tabId, /** @type {Request} */ { sites }) {
  await settle(tabId);
  const frame = await allowedFrame(tabId, sites);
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
  if ((await allowedFrame(tabId, sites)).loaderId !== frame.loaderId) {
    throw new Refusal("the page changed during the screenshot: try again");
  }
  if (data.length > 12_000_000) throw new Refusal("the screenshot is too large");
  return { tabId, data };
}

async function close(/** @type {number} */ tabId, /** @type {Request} */ request) {
  // Attached, a beforeunload dialog is dismissed here instead of being shown to the user.
  await attach(tabId).catch(() => {});
  checkDeadline(request);
  await chrome.tabs.remove(tabId);
  await sleep(200);
  if (await chrome.tabs.get(tabId).catch(() => undefined)) {
    throw new Refusal("the page blocked closing the tab");
  }
  await release(tabId);
  return { tabId, closed: true };
}

const tabTools = { read, click, type, scroll, screenshot, close };

/** One request at a time per tab. @type {Map<number, Promise<unknown>>} */
const queues = new Map();

/** @returns {Promise<object>} */
async function handle(/** @type {Request} */ request) {
  const { method, params, sites } = request;
  if (method === "ping") return {};
  if (!sites.length) throw new Refusal("policy denies browser tools: no allowed sites");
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
  queues.set(
    tabId,
    next.catch(() => {}),
  );
  return next;
}

/** Dialogs dismissed since the last reply, with text only from allowed sites. */
function takeDialogs(/** @type {number} */ tabId, /** @type {string[]} */ sites) {
  const seen = dialogs.get(tabId);
  dialogs.delete(tabId);
  return seen?.map(({ type, message, url }) =>
    isAllowed(url, sites) ? { type, message, dismissed: true } : { type, dismissed: true },
  );
}

async function answer(/** @type {Request} */ request) {
  let reply;
  try {
    const result = await handle(request);
    const tabId = "tabId" in result ? /** @type {number} */ (result.tabId) : undefined;
    const dismissed = tabId === undefined ? undefined : takeDialogs(tabId, request.sites);
    reply = { id: request.id, ok: true, result: { ...result, dialogs: dismissed } };
  } catch (error) {
    // Chrome's own messages can name URLs.
    let message =
      error instanceof Refusal
        ? error.message
        : `browser operation failed: ${String(error).replace(/[a-z-]+:\/\/[^\s"']*/gi, "<url>")}`;
    const { tabId } = request.params;
    const dismissed = tabId === undefined ? undefined : takeDialogs(tabId, request.sites);
    if (dismissed) message += ` (dismissed ${dismissed.map((d) => d.type).join(", ")} dialog)`;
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
    const list = dialogs.get(tabId) ?? [];
    list.push({ type: event.type, message: String(event.message).slice(0, 200), url: event.url });
    dialogs.set(tabId, list.slice(-5));
    // Dismiss, never accept.
    void cdp(tabId, "Page.handleJavaScriptDialog", { accept: false }).catch(() => {});
  } else if (method === "Page.lifecycleEvent" && event.name === "load") {
    const seen = loads.get(tabId) ?? new Set();
    loads.set(tabId, seen.add(event.loaderId));
  }
});

chrome.debugger.onDetach.addListener((source, reason) => {
  const tabId = source.tabId;
  if (tabId === undefined) return;
  // The user pressed Cancel on Chrome's banner: stop using the tab.
  if (reason === "canceled_by_user") void release(tabId);
  else forget(tabId);
});

/** The latest tab each Friday tab opened. @type {Map<number, number>} */
const children = new Map();

/*
 * Chrome names the real opener here, unlike tabs.Tab.openerTabId. Registered at top level, so it
 * wakes a stopped service worker, and ownership is loaded from session storage before deciding.
 */
chrome.webNavigation.onCreatedNavigationTarget.addListener(async ({ sourceTabId, tabId }) => {
  if (!(await owned).has(sourceTabId)) return;
  await adopt(tabId);
  children.set(sourceTabId, tabId);
  // Attaching now means its dialogs are dismissed.
  await attach(tabId);
});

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
    const reply = await answer(message);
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
