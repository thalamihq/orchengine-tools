"use strict";
/**
 * Fixture harness for init.js: stubs the Rune host (@opencode/plugin, @opencode/ui and the
 * Server/Layout/Sessions/Models/Windows services) and feeds RPC payloads shaped like the server
 * plugin's answers (`../plugin/rpc.js`, which mirror `../src/types.zig`).
 *
 * Run: bun tests/fixture-harness.js
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");

const INIT_PATH = path.join(__dirname, "..", "init.js");
const PLUGIN_FIXTURES = path.join(__dirname, "..", "..", "plugin", "test", "fixtures");
const NOW = 1766000060000; // a minute after the fixtures' generated_at_ms

function loadInit(stubRequire) {
    const source = fs.readFileSync(INIT_PATH, "utf8");
    const mod = { exports: {} };
    const fn = new Function("require", "module", "exports", "__filename", "__dirname", source);
    fn(stubRequire, mod, mod.exports, INIT_PATH, path.dirname(INIT_PATH));
    return mod.exports;
}

const readFixture = (name) => JSON.parse(fs.readFileSync(path.join(PLUGIN_FIXTURES, name), "utf8"));

function makeUi() {
    return {
        text: (content, props) => ({ kind: "text", content: String(content), props: props || {} }),
        row: (props, children) => ({ kind: "row", props, children }),
        col: (props, children) => ({ kind: "col", props, children }),
        button: (props) => ({ kind: "button", props }),
        metric: (props) => ({ kind: "metric", props }),
        progressCircle: (props) => ({ kind: "progressCircle", props }),
    };
}

function collectText(node, out) {
    if (!node || typeof node !== "object") return out;
    if (node.kind === "text") out.push(node.content);
    if (node.kind === "button" && node.props) out.push("[" + String(node.props.text || "") + "]");
    if (node.kind === "metric" && node.props) out.push(String(node.props.text || ""));
    (node.children || []).forEach((c) => collectText(c, out));
    return out;
}

function findButtons(node, out) {
    out = out || [];
    if (!node || typeof node !== "object") return out;
    if (node.kind === "button") out.push(node);
    (node.children || []).forEach((c) => findButtons(c, out));
    return out;
}

async function flush() {
    for (let i = 0; i < 40; i++) await new Promise((r) => setImmediate(r));
}

const ok = (output) => ({ ok: true, status: 200, json: { output }, text: "" });

async function scenario(name, setup, fn) {
    const state = { rpcCalls: [], services: [], panel: null, pill: null, titlebar: null, commands: {}, events: {}, goUsage: undefined };
    const realNow = Date.now;
    const realSetInterval = global.setInterval;
    let windowSetup = null;

    Date.now = () => NOW;
    global.setInterval = () => 0;
    const stubRequire = (request) => {
        if (request === "@opencode/plugin") return { defineWindow: (f) => { windowSetup = f; return {}; } };
        if (request === "@opencode/ui") return makeUi();
        return require(request);
    };

    const Server = {
        OnEvent: (prefix) => ({ Connect: (cb) => { state.events[prefix] = cb; return { dispose() {} }; } }),
        RpcAsync: (id, method, input, opts) => {
            state.rpcCalls.push({ id, method, input, opts });
            return Promise.resolve(setup.rpc(method, input, state));
        },
    };
    const services = {
        Layout: { TogglePanel: (id) => { state.toggled = id; } },
        Server,
        Sessions: setup.sessions ? { Get: setup.sessions } : undefined,
        Models: { SetGoUsage: (go) => { state.goUsage = go; } },
        Windows: { Open: (id) => { state.opened = id; } },
    };
    const ctx = {
        GetService: (n) => { state.services.push(n); return services[n]; },
        CreateSignal: () => {
            let version = 0;
            return { Fire: () => { version += 1; }, Version: () => version };
        },
        AddPanel: (s) => { state.panel = s; },
        AddComposerPill: (s) => { state.pill = s; },
        AddTitlebarItem: (s) => { state.titlebar = s; },
        AddWindow: (s) => { state.window = s; },
        AddCommand: (s) => { state.commands[s.id] = s; },
    };
    const view = { Memo: (key, ver, f) => f(), Handler: (f) => f };
    const props = { directory: "/work/proj", sessionId: "s1" };
    const api = {
        state,
        tree: () => state.panel.render(view, props),
        menu: () => state.pill.renderMenu(view, props),
        window: () => state.window.render(view, { width: 640, height: 720 }),
        text: () => collectText(state.panel.render(view, props), []).join("\n"),
        press: async (text) => {
            const btn = findButtons(state.panel.render(view, props)).find((b) => String(b.props.text).indexOf(text) >= 0);
            assert(btn, "button rendered: " + text);
            btn.props.onPress();
            await flush();
            // The host redraws after a fired signal; a render may start a load of its own.
            state.panel.render(view, props);
            await flush();
        },
        pill: () => state.pill.show(props),
    };

    try {
        loadInit(stubRequire);
        assert(windowSetup, "defineWindow captured");
        windowSetup(ctx);
        await flush();
        await fn(api);
        console.log("ok - " + name);
    } finally {
        Date.now = realNow;
        global.setInterval = realSetInterval;
    }
}

const stateOf = (snapshot, extra) => Object.assign({ snapshot, error: null, refreshing: false }, extra);

async function main() {
    const snapshot = readFixture("snapshot.json");
    const allowance = { report: readFixture("allowance.json"), error: null };

    await scenario("the panel draws the server's rows as given, from the snapshot RPC", {
        rpc: (method) => ok(stateOf(snapshot)),
    }, async (a) => {
        assert.deepStrictEqual(a.state.rpcCalls[0].id, "orchengine.usage");
        assert.deepStrictEqual(a.state.rpcCalls[0].method, "snapshot");
        assert.strictEqual(a.state.rpcCalls[0].opts.timeout, 30);
        const text = a.text();
        assert(text.includes("OpenAI (Plus)"), text);
        assert(text.includes("42% left"), "value_text");
        assert(text.includes("resets in 3h 0m"), "detail_text");
        assert(text.includes("80% left"));
        assert(text.includes("Anthropic: login expired, sign in again in OpenCode"), "provider error_text");
        assert(text.includes("Updated 1 min ago"), text);
        assert(!a.state.services.includes("Process"), "no process spawning");
    });

    await scenario("the refresh button calls refresh and shows the new state", {
        rpc: (method) => {
            if (method === "refresh") {
                const next = JSON.parse(JSON.stringify(snapshot));
                next.providers[0].rows[0].value_text = "10% left";
                next.providers[0].rows[0].percent_remaining = 10;
                return ok(stateOf(next));
            }
            return ok(stateOf(snapshot));
        },
    }, async (a) => {
        await a.press("Refresh from providers");
        const last = a.state.rpcCalls[a.state.rpcCalls.length - 1];
        assert.strictEqual(last.method, "refresh");
        assert.strictEqual(last.opts.timeout, 120);
        assert(a.text().includes("10% left"));
    });

    await scenario("a failed RPC and a server-side refresh error are shown, not hidden", {
        rpc: (method) => (method === "snapshot"
            ? ok(stateOf(snapshot, { error: "orch-usage quota timed out after 60s" }))
            : { ok: false, status: 500, json: { type: "rpc.internal", message: "boom" }, text: "" }),
    }, async (a) => {
        assert(a.text().includes("orch-usage quota timed out after 60s"), "last good snapshot plus the server's error");
        await a.press("Refresh from providers");
        assert(a.text().includes("rpc.internal: boom"), a.text());
    });

    await scenario("no snapshot yet: the panel says why instead of drawing nothing", {
        rpc: () => ok(stateOf(null, { error: "orch-usage binary not found at /x (build it with zig build, or set ORCH_USAGE_BIN)" })),
    }, async (a) => {
        const text = a.text();
        assert(text.includes("No quota snapshot yet."), text);
        assert(text.includes("binary not found"), text);
    });

    await scenario("a changed event replaces the snapshot, another folder's does not", {
        rpc: () => ok(stateOf(snapshot)),
    }, async (a) => {
        a.text(); // noteDirectory
        const next = JSON.parse(JSON.stringify(snapshot));
        next.providers[0].rows[0].value_text = "7% left";
        a.state.events["rpc.orchengine.usage.changed"]({ directory: "/other", data: stateOf(next) });
        assert(!a.text().includes("7% left"));
        a.state.events["rpc.orchengine.usage.changed"]({ directory: "/work/proj", data: stateOf(next) });
        assert(a.text().includes("7% left"));
    });

    await scenario("the composer pill shows the lowest row's value_text and a tone when low", {
        rpc: () => ok(stateOf(snapshot)),
    }, async (a) => {
        const pill = a.pill();
        assert.strictEqual(pill.label, "Quota 42% left");
        assert.strictEqual(pill.tone, undefined);
        assert(pill.title.includes("resets in 3h 0m"));
        const titlebar = a.state.titlebar.show();
        assert.strictEqual(titlebar.label, "OpenAI 43%");
    });

    await scenario("the pill follows the session's provider and warns below 10%", {
        rpc: () => {
            const next = JSON.parse(JSON.stringify(snapshot));
            next.providers[0].rows[1].percent_remaining = 5;
            next.providers[0].rows[1].value_text = "5% left";
            return ok(stateOf(next));
        },
        sessions: () => ({ providerId: "openai" }),
    }, async (a) => {
        const pill = a.pill();
        assert.strictEqual(pill.label, "Quota 5% left");
        assert.strictEqual(pill.tone, "danger");
    });

    await scenario("compact preview and window scroll independently without observation details or summary button", {
        rpc: (method) => {
            if (method !== "allowance") return ok(stateOf(snapshot));
            const report = readFixture("allowance.json");
            report.pools[0].note = "Calibration detail. ".repeat(10);
            return ok({ report, error: null });
        },
    }, async (a) => {
        // Quota tab must not show the Summary only toggle.
        assert(!a.text().includes("Summary only"), "Summary only button removed");
        assert(!a.text().includes("Show all"), "Show all button removed");
        await a.press("Allowance");
        for (const surface of [a.menu(), a.window()]) {
            assert(surface.children[1].props.scrollY);
            assert(findButtons(surface.children[2]).some((b) => b.props.text === "Reload allowance"));
        }
        assert(!collectText(a.window(), []).includes("[Open usage window]"));
        assert(collectText(a.menu(), []).includes("[Open usage window]"));
        const full = a.text();
        assert(!full.includes("Calculation details"), "no calculation details toggle");
        assert(!full.includes("Calibration detail"), "no observation note");
        assert(!full.includes("confidence"), "no confidence text");
        assert(!full.includes("samples"), "no sample count text");
        assert(full.includes("December spend") && full.includes("$42.50"), "month total shown");
        assert(full.includes("$31.60 this month"), "pool month spend shown");
        const preview = collectText(a.menu(), []).join("\n");
        assert(a.menu().props.clip && preview.includes("0.12x"), preview);
        assert(preview.includes("December spend") && preview.includes("$42.50"), preview);
        assert(preview.includes("$31.60 this month"), preview);
        assert(!preview.includes("Calibration detail") && !preview.includes("confidence") && !preview.includes("baseline"), preview);
        await a.press("Reload allowance");
        const reloadCall = a.state.rpcCalls.filter((c) => c.method === "allowance").pop();
        assert.deepStrictEqual(reloadCall.input, { sync: true });
    });

    await scenario("the allowance view shows overall result, models and month spend without methodology", {
        rpc: (method) => (method === "allowance" ? ok(allowance) : ok(stateOf(snapshot))),
    }, async (a) => {
        await a.press("Allowance");
        const call = a.state.rpcCalls.find((c) => c.method === "allowance");
        assert(call, "allowance RPC called");
        assert.strictEqual(call.opts.timeout, 60);
        const text = a.text();
        assert(text.includes("OpenAI Plus"), text);
        assert(text.includes("≈8.3× list ($166/mo cap)"), text);
        assert(text.includes("December spend") && text.includes("$42.50"), text);
        assert(text.includes("$31.60 this month"), text);
        assert(text.includes("gpt-5"));
        assert(text.includes("0.12x"), "value_text");
        assert(text.includes("not enough data"), "value_text without a multiplier");
        assert(!text.includes("confidence"), "no confidence");
        assert(!text.includes("unattributed"), "no unattributed text");
        assert(!text.includes("could not be attributed"), "no note");
        assert(!text.includes("baseline"), "no baseline");
        await a.press("Quota");
        assert(a.text().includes("42% left"), "back to the limits view");
    });

    await scenario("an allowance failure keeps the error visible", {
        rpc: (method) => (method === "allowance" ? ok({ report: null, error: "orch-usage allowance exited with code 1" }) : ok(stateOf(snapshot))),
    }, async (a) => {
        await a.press("Allowance");
        assert(a.text().includes("orch-usage allowance exited with code 1"));
    });

    await scenario("OpenCode Go rows feed the model picker meter", {
        rpc: () => {
            const next = JSON.parse(JSON.stringify(snapshot));
            const go = (window, pct, resets) => ({
                id: "opencode-go." + window, provider_id: "opencode-go", label: window, window,
                percent_remaining: pct, resets_at_ms: resets, value_text: pct + "% left", detail_text: "",
            });
            next.providers.push({
                id: "opencode-go", name: "OpenCode Go", ok: true, error_text: null,
                rows: [go("five_hour", 90, 111), go("weekly", 50, 222), go("monthly", 0, 333)],
            });
            return ok(stateOf(next));
        },
    }, async (a) => {
        assert.deepStrictEqual(a.state.goUsage, {
            rolling: { percent: 10, limited: false, resetsAt: 111 },
            weekly: { percent: 50, limited: false, resetsAt: 222 },
            monthly: { percent: 100, limited: true, resetsAt: 333 },
        });
    });

    await scenario("the Review view shows the server's texts and a day picker (today, yesterday, 7 days)", {
        rpc: (method, input) => {
            if (method === "review") {
                const report = readFixture("review.json");
                if (input.days === 7) report.day = "last 7 days";
                return ok({ report: report, error: null });
            }
            return ok(stateOf(snapshot));
        },
    }, async (a) => {
        await a.press("Review");
        const first = a.state.rpcCalls.find((c) => c.method === "review");
        assert(first, "review RPC called");
        assert.deepStrictEqual(first.input, { day: "today" });
        assert.strictEqual(first.opts.timeout, 60);
        let text = a.text();
        assert(text.includes("[● Review]") || text.includes("[Review]"), text);
        assert(text.includes("2025-12-17 (Europe/Lisbon)"), text);
        assert(text.includes("Labels could not be read"), "notes about unreadable state files");
        assert(text.includes("Plus Weekly · Work") && text.includes("18% left ⚠") && text.includes("resets Dec 19, 15:04"), "quota lines");
        assert(text.includes("Sessions\n3") && text.includes("List price\n$12.50"), "at a glance");
        assert(text.includes("Active\n1.5h") && text.includes("Inactive 1h · Subagents 1"), text);
        assert(text.indexOf("List price") < text.indexOf("Plus Weekly"), "summary before quota");
        const preview = collectText(a.menu(), []).join("\n");
        assert(preview.includes("List price") && preview.includes("Models") && !preview.includes("Top sessions"));
        assert(text.includes("13.04M input · 3075K output · 454.8M cache read"), "token split");
        assert(text.includes("Understanding 66% · Writing 2% · Fix+verify 2% · Planning 12% · Other 18%"), "category split");
        assert(text.includes("Refactor the parser") && text.includes("$9.10") && text.includes("1.1h · 3 redundant reads"), "top sessions");
        assert(text.includes("Fix CI") && text.includes("0.4h · useful"), "outcome on a session");
        assert(!text.includes("Free chat"), "sessions without value are not top sessions");
        assert(text.includes("openai/gpt-5#high") && text.includes("useful (1)\n$3.40") && text.includes("Unlabeled sessions: 1"), text);
        assert(text.includes("Try range reads before full-file reads"), "experiments");
        await a.press("Yesterday");
        assert.deepStrictEqual(a.state.rpcCalls.filter((c) => c.method === "review").pop().input, { day: "yesterday" });
        await a.press("7 days");
        assert.deepStrictEqual(a.state.rpcCalls.filter((c) => c.method === "review").pop().input, { days: 7 });
        assert(a.text().includes("last 7 days"));
        assert(!a.state.services.includes("Process"), "no process spawning");
    });

    await scenario("a review failure keeps the error visible", {
        rpc: (method) => (method === "review" ? ok({ report: null, error: "orch-usage review timed out after 30s" }) : ok(stateOf(snapshot))),
    }, async (a) => {
        await a.press("Review");
        assert(a.text().includes("orch-usage review timed out after 30s"));
    });

    await scenario("commands: toggle, allowance, review and refresh", {
        rpc: () => ok(stateOf(snapshot)),
    }, async (a) => {
        assert.deepStrictEqual(Object.keys(a.state.commands).sort(), ["allowance", "refresh", "review", "toggle"]);
        assert.strictEqual(a.state.commands.toggle.slash.name, "quota-panel", "no clash with the server's /quota");
        a.state.commands.refresh.run();
        await flush();
        assert.strictEqual(a.state.rpcCalls[a.state.rpcCalls.length - 1].method, "refresh");
    });

    // The plugin is CommonJS Psychoscript that never spawns a process or imports ES modules.
    const source = fs.readFileSync(INIT_PATH, "utf8").replace(/\/\/.*|\/\*[\s\S]*?\*\//g, "");
    assert(!/^\s*(import|export)\s/m.test(source), "no ES import/export");
    assert(!/GetService\(["']Process["']\)|\bProcess\.|child_process/.test(source), "no process spawning");
    console.log("ok - init.js is CommonJS without process spawning");
    console.log("all scenarios passed");
}

main().catch((error) => {
    console.error(error);
    process.exit(1);
});
