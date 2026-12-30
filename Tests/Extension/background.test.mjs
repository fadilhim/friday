// Tests of the extension's service worker against a stubbed chrome API: node --test Tests/Extension/*.mjs
import assert from "node:assert/strict";
import { test } from "node:test";

const TAB = 7;
const URL_A = "https://a.example/";
const event = () => {
  const listeners = [];
  return { addListener: (fn) => listeners.push(fn), emit: (...args) => listeners.map((fn) => fn(...args)) };
};

/** Replies to chrome.debugger commands by method; tests override single entries. */
const commands = {
  "Page.getFrameTree": () => ({ frameTree: { frame: { id: "f", loaderId: "l", url: URL_A } } }),
  "Page.createIsolatedWorld": () => ({ executionContextId: 1 }),
  "Runtime.callFunctionOn": ({ objectId, arguments: args }) => {
    if (objectId) return { result: { value: { url: URL_A, snapshot: "" } } };
    token = args[0].value;
    return { result: { objectId: "snapshot" } };
  },
};
let token;
const removed = [];
const replies = new Map();
const onMessage = event();
const onDebuggerEvent = event();

globalThis.chrome = {
  storage: { session: { get: async (key) => (key === "owned" ? { owned: [TAB] } : {}), set: async () => {} } },
  debugger: {
    onEvent: onDebuggerEvent,
    onDetach: event(),
    attach: async () => {},
    detach: async () => {},
    sendCommand: async (_target, method, params) => commands[method]?.(params) ?? {},
  },
  scripting: { executeScript: async () => [] },
  tabs: {
    onRemoved: event(),
    onReplaced: event(),
    get: async (id) => ({ id, windowId: 1, groupId: 1, status: "complete", url: URL_A }),
    create: async () => ({ id: 8 }),
    update: async () => {
      throw new Error("adoption failed");
    },
    remove: async (id) => void removed.push(id),
  },
  tabGroups: {},
  webNavigation: { onCommitted: event(), onCompleted: event(), onCreatedNavigationTarget: event() },
  runtime: {
    onStartup: event(),
    onInstalled: event(),
    connectNative: () => ({
      onMessage,
      onDisconnect: event(),
      postMessage: (reply) => replies.get(reply.id)(reply),
    }),
  },
  alarms: { create: () => {}, onAlarm: event() },
};
await import("../../extension/background.js");

let lastId = 0;
const request = (method, params) =>
  new Promise((resolve) => {
    const id = ++lastId;
    replies.set(id, resolve);
    onMessage.emit({ id, method, params, sites: ["https://a.example"], deadline: Date.now() + 10_000 });
  });

test("a new tab that cannot be adopted is closed", async () => {
  const reply = await request("navigate", { url: URL_A });
  assert.equal(reply.ok, false);
  assert.match(reply.error, /adoption failed/);
  assert.deepEqual(removed, [8]);
});

test("a ref with anything after its number is stale", async () => {
  assert.equal((await request("read", { tabId: TAB })).ok, true);
  let reached = 0;
  const original = commands["Runtime.callFunctionOn"];
  commands["Runtime.callFunctionOn"] = () => {
    reached++;
    return { result: { value: { error: "reached the element" } } };
  };
  const malformed = await request("click", { tabId: TAB, ref: `${token}-0-extra` });
  assert.match(malformed.error, /^stale ref/);
  assert.equal(reached, 0);
  const valid = await request("click", { tabId: TAB, ref: `${token}-0` });
  assert.match(valid.error, /^reached the element/);
  commands["Runtime.callFunctionOn"] = original;
});

test("a snapshot that throws in the page is refused", async () => {
  const original = commands["Runtime.callFunctionOn"];
  // Only the snapshot itself throws: reading `result` off the error object then gives undefined.
  commands["Runtime.callFunctionOn"] = ({ objectId }) =>
    objectId ? { result: {} } : { result: { objectId: "error" }, exceptionDetails: {} };
  const reply = await request("read", { tabId: TAB });
  assert.equal(reply.error, "the page could not be inspected");
  commands["Runtime.callFunctionOn"] = original;
});

test("a dialog is reported as dismissed only when Chrome confirms it", async () => {
  const open = () =>
    onDebuggerEvent.emit({ tabId: TAB }, "Page.javascriptDialogOpening", {
      type: "confirm",
      message: "Sure?",
      url: URL_A,
    });
  open();
  const confirmed = await request("read", { tabId: TAB });
  assert.deepEqual(confirmed.result.dialogs, [{ type: "confirm", message: "Sure?", dismissed: true }]);

  commands["Page.handleJavaScriptDialog"] = () => {
    throw new Error("no dialog is showing");
  };
  open();
  const failed = await request("read", { tabId: TAB });
  assert.deepEqual(failed.result.dialogs, [{ type: "confirm", message: "Sure?", dismissed: false }]);
  open();
  const refused = await request("click", { tabId: TAB, ref: "nope" });
  assert.match(refused.error, /\(could not dismiss confirm dialog\)$/);
});
