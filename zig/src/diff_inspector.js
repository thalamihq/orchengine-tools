(function () {
    "use strict";

    const data = window.__zdependsDiff;
    const root = document.querySelector("[data-diff-workspace]");
    if (!data || !root) return;

    const chunkCache = Object.create(null);
    const pendingChunks = Object.create(null);
    const storageKey = "zdepends-review:" + (data.title || "report") + ":" + (data.baseLabel || "base");
    const splitKey = "zdepends-split-pct";

    window.__zdependsRegisterChunk = function (chunkId, entries) {
        chunkCache[chunkId] = entries || Object.create(null);
    };

    if (window.__zdependsInlineChunks) {
        Object.keys(window.__zdependsInlineChunks).forEach(function (k) {
            chunkCache[k] = window.__zdependsInlineChunks[k];
        });
    }

    function loadSavedReviews() {
        try {
            const raw = window.localStorage.getItem(storageKey);
            return raw ? JSON.parse(raw) : Object.create(null);
        } catch (_) {
            return Object.create(null);
        }
    }

    function saveReviews(map) {
        try {
            window.localStorage.setItem(storageKey, JSON.stringify(map));
        } catch (_) {}
    }

    const reviewed = loadSavedReviews();
    const fileStorageKey = storageKey + ":files";
    function loadSavedFileViews() {
        try {
            const raw = window.localStorage.getItem(fileStorageKey);
            return raw ? JSON.parse(raw) : Object.create(null);
        } catch (_) {
            return Object.create(null);
        }
    }
    function saveFileViews(map) {
        try {
            window.localStorage.setItem(fileStorageKey, JSON.stringify(map));
        } catch (_) {}
    }

    const fileViewed = loadSavedFileViews();
    let activeTab = "files";
    let filterMode = "all";
    let sortMode = "file";
    let searchQuery = "";
    let fileFilterMode = "all";
    let fileSearchQuery = "";
    let activeFilePath = null;
    const fileCollapsed = Object.create(null);
    const fileRendered = Object.create(null);
    const fileLoading = Object.create(null);
    const fileDiffExpansion = Object.create(null);
    const FILE_DIFF_CONTEXT = 3;
    const FILE_EXPAND_STEP = 20;
    let fileObserver = null;
    let selectedId = null;
    let activeEdge = null; // { caller, callee }
    let sourceView = "diff"; // diff | head | base | refs
    let expandedStruct = null;
    let selectionSeq = 0;
    let historyStack = [];
    let historyPos = -1;
    let graphLoaded = false;
    let graphLoading = false;
    let hoverTimer = null;

    const fnMap = data.fns || Object.create(null);
    const structMap = data.structs || Object.create(null);
    const callSites = data.callSites || [];
    const changedIds = data.changedIds || [];
    const diffFiles = data.files || [];

    diffFiles.forEach(function (f) {
        if (fileViewed[f.path] === f.hash) {
            fileCollapsed[f.path] = true;
        }
    });

    const sitesByCallee = Object.create(null);
    const sitesByCaller = Object.create(null);
    const sitesByPair = Object.create(null);
    callSites.forEach(function (cs) {
        if (!sitesByCallee[cs.callee]) sitesByCallee[cs.callee] = [];
        sitesByCallee[cs.callee].push(cs);
        if (!sitesByCaller[cs.caller]) sitesByCaller[cs.caller] = [];
        sitesByCaller[cs.caller].push(cs);
        const pairKey = cs.caller + "->" + cs.callee;
        if (!sitesByPair[pairKey]) sitesByPair[pairKey] = [];
        sitesByPair[pairKey].push(cs);
    });

    function isReviewed(id) {
        const fn = fnMap[id];
        if (!fn) return false;
        return reviewed[id] === fn.hash;
    }

    function toggleReviewed(id) {
        const fn = fnMap[id];
        if (!fn) return;
        if (reviewed[id] === fn.hash) {
            delete reviewed[id];
        } else {
            reviewed[id] = fn.hash;
        }
        saveReviews(reviewed);
        renderFunctionList();
        renderProgress();
        renderInspectorHeader();
        scheduleIdlePrefetch();
    }

    function loadChunk(chunkId) {
        if (!chunkId) return Promise.resolve(null);
        if (chunkCache[chunkId]) return Promise.resolve(chunkCache[chunkId]);
        if (pendingChunks[chunkId]) return pendingChunks[chunkId];

        const p = new Promise(function (resolve, reject) {
            const script = document.createElement("script");
            script.src = "sources/" + chunkId + ".js";
            script.async = true;
            let settled = false;
            const timer = window.setTimeout(function () {
                if (settled) return;
                settled = true;
                delete pendingChunks[chunkId];
                reject(new Error("Timed out loading source chunk " + chunkId));
            }, 15000);

            script.onload = function () {
                if (settled) return;
                settled = true;
                window.clearTimeout(timer);
                delete pendingChunks[chunkId];
                if (chunkCache[chunkId]) {
                    resolve(chunkCache[chunkId]);
                } else {
                    reject(new Error("Chunk " + chunkId + " did not register data"));
                }
            };
            script.onerror = function () {
                if (settled) return;
                settled = true;
                window.clearTimeout(timer);
                delete pendingChunks[chunkId];
                reject(new Error("Failed to load sources/" + chunkId + ".js"));
            };
            document.head.appendChild(script);
        });
        pendingChunks[chunkId] = p;
        return p;
    }

    function prefetchFn(id) {
        const fn = fnMap[id];
        if (!fn) return;
        if (fn.headChunk && !chunkCache[fn.headChunk]) loadChunk(fn.headChunk).catch(function () {});
        if (fn.baseChunk && !chunkCache[fn.baseChunk]) loadChunk(fn.baseChunk).catch(function () {});
    }

    function scheduleHoverPrefetch(id) {
        if (hoverTimer) window.clearTimeout(hoverTimer);
        hoverTimer = window.setTimeout(function () {
            prefetchFn(id);
        }, 100);
    }

    function cancelHoverPrefetch() {
        if (hoverTimer) {
            window.clearTimeout(hoverTimer);
            hoverTimer = null;
        }
    }

    function scheduleIdlePrefetch() {
        const list = getFilteredIds();
        if (!list.length) return;
        const idx = selectedId ? list.indexOf(selectedId) : -1;
        let nextId = null;
        for (let i = idx + 1; i < list.length; i++) {
            if (!isReviewed(list[i])) {
                nextId = list[i];
                break;
            }
        }
        if (!nextId) return;
        const run = function () { prefetchFn(nextId); };
        if (window.requestIdleCallback) {
            window.requestIdleCallback(run, { timeout: 800 });
        } else {
            window.setTimeout(run, 250);
        }
    }

    function loadDependencyGraphIfNeeded() {
        if (graphLoaded || graphLoading) return;
        if (window.dependencyGraphData) {
            graphLoaded = true;
            if (window.__zdependsInitGraph) window.__zdependsInitGraph();
            return;
        }
        if (!data.graphChunk) return;
        graphLoading = true;
        const statusEl = document.querySelector("[data-graph-lazy-status]");
        if (statusEl) statusEl.textContent = "Loading dependency graph…";

        window.__zdependsOnGraphLoaded = function () {
            graphLoaded = true;
            graphLoading = false;
            if (statusEl) statusEl.hidden = true;
            if (window.__zdependsInitGraph) window.__zdependsInitGraph();
        };

        const script = document.createElement("script");
        script.src = data.graphChunk;
        script.async = true;
        script.onerror = function () {
            graphLoading = false;
            if (statusEl) statusEl.textContent = "Could not load " + data.graphChunk;
        };
        document.head.appendChild(script);
    }

    // Priority categories (transparent, non-arbitrary).
    function priorityGroup(fn) {
        if (fn.status === "modified" && fn.isPub && fn.sigChanged) return { rank: 0, label: "Public contract changes" };
        if (fn.capChanged && ((fn.alloc && !fn.baseAlloc) || (fn.io && !fn.baseIo))) return { rank: 1, label: "New allocator / Io requirements" };
        if (fn.status === "modified" && fn.sigChanged) return { rank: 2, label: "Contract changes" };
        if ((fn.status === "modified" || fn.status === "added") && (fn.callers || 0) >= 2) return { rank: 3, label: "Changed functions with multiple callers" };
        if (fn.status === "modified") return { rank: 4, label: "Implementation-only changes" };
        if (fn.status === "added" && fn.isPub) return { rank: 5, label: "New public functions" };
        if (fn.status === "added") return { rank: 6, label: "New private helpers" };
        return { rank: 7, label: "Removed functions" };
    }

    function displayName(fn) {
        return fn.parent ? fn.parent + "." + fn.name : fn.name;
    }

    function getFilteredIds() {
        const q = searchQuery.trim().toLowerCase();
        const out = changedIds.filter(function (id) {
            const fn = fnMap[id];
            if (!fn) return false;
            if (filterMode === "added" && fn.status !== "added") return false;
            if (filterMode === "modified" && fn.status !== "modified") return false;
            if (filterMode === "removed" && fn.status !== "removed") return false;
            if (filterMode === "contract" && !fn.sigChanged) return false;
            if (filterMode === "capability" && !fn.capChanged) return false;
            if (filterMode === "unreviewed" && isReviewed(id)) return false;
            if (q) {
                const hay = (displayName(fn) + " " + fn.file + " " + (fn.sig || "")).toLowerCase();
                if (hay.indexOf(q) === -1) return false;
            }
            return true;
        });

        if (sortMode === "priority") {
            out.sort(function (a, b) {
                const pa = priorityGroup(fnMap[a]);
                const pb = priorityGroup(fnMap[b]);
                if (pa.rank !== pb.rank) return pa.rank - pb.rank;
                if ((fnMap[b].callers || 0) !== (fnMap[a].callers || 0)) return (fnMap[b].callers || 0) - (fnMap[a].callers || 0);
                return displayName(fnMap[a]).localeCompare(displayName(fnMap[b]));
            });
        }
        return out;
    }

    function el(tag, className, text) {
        const node = document.createElement(tag);
        if (className) node.className = className;
        if (text !== undefined && text !== null) node.textContent = String(text);
        return node;
    }

    // Lightweight, XSS-safe Zig syntax highlighter returning DocumentFragment of spans.
    const ZIG_KW = new Set([
        "const", "var", "fn", "pub", "return", "if", "else", "while", "for", "switch",
        "try", "catch", "orelse", "defer", "errdefer", "struct", "enum", "union", "error",
        "comptime", "inline", "break", "continue", "and", "or", "true", "false", "null",
        "undefined", "unreachable", "void", "bool", "anytype", "anyerror", "anyopaque",
        "usize", "isize", "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "f32", "f64",
        "test", "extern", "export", "packed", "threadlocal", "async", "await", "suspend", "resume",
    ]);

    function highlightZigLine(line) {
        const frag = document.createDocumentFragment();
        let i = 0;
        const n = line.length;
        let plainStart = 0;

        function flushPlain(end) {
            if (end > plainStart) {
                frag.appendChild(document.createTextNode(line.slice(plainStart, end)));
            }
        }

        while (i < n) {
            const ch = line[i];
            if (ch === "/" && i + 1 < n && line[i + 1] === "/") {
                flushPlain(i);
                frag.appendChild(el("span", "tok-com", line.slice(i)));
                plainStart = n;
                break;
            }
            if (ch === '"' || ch === "'") {
                flushPlain(i);
                const quote = ch;
                let j = i + 1;
                while (j < n) {
                    if (line[j] === "\\" && j + 1 < n) {
                        j += 2;
                        continue;
                    }
                    if (line[j] === quote) {
                        j += 1;
                        break;
                    }
                    j += 1;
                }
                frag.appendChild(el("span", "tok-str", line.slice(i, j)));
                i = j;
                plainStart = i;
                continue;
            }
            if (ch === "@") {
                let j = i + 1;
                while (j < n && /[A-Za-z0-9_]/.test(line[j])) j++;
                if (j > i + 1) {
                    flushPlain(i);
                    frag.appendChild(el("span", "tok-builtin", line.slice(i, j)));
                    i = j;
                    plainStart = i;
                    continue;
                }
            }
            if (/[A-Za-z_]/.test(ch)) {
                let j = i + 1;
                while (j < n && /[A-Za-z0-9_]/.test(line[j])) j++;
                const word = line.slice(i, j);
                if (ZIG_KW.has(word)) {
                    flushPlain(i);
                    frag.appendChild(el("span", "tok-kw", word));
                    plainStart = j;
                } else if (/^[A-Z][A-Za-z0-9_]*$/.test(word)) {
                    flushPlain(i);
                    frag.appendChild(el("span", "tok-type", word));
                    plainStart = j;
                }
                i = j;
                continue;
            }
            if (/[0-9]/.test(ch) && (i === 0 || !/[A-Za-z0-9_]/.test(line[i - 1]))) {
                let j = i + 1;
                while (j < n && /[0-9a-fA-FxXoObB_.]/.test(line[j])) j++;
                flushPlain(i);
                frag.appendChild(el("span", "tok-num", line.slice(i, j)));
                i = j;
                plainStart = i;
                continue;
            }
            i++;
        }
        flushPlain(n);
        return frag;
    }

    function splitFileLines(text) {
        if (!text) return [];
        const trimmed = text.charCodeAt(text.length - 1) === 10 ? text.slice(0, -1) : text;
        return trimmed.split("\n");
    }

    // Prefix/suffix-trimmed Myers O(ND) line diff; handles full files fast.
    function computeLineDiff(baseLines, headLines) {
        const m0 = baseLines.length;
        const n0 = headLines.length;
        let prefix = 0;
        while (prefix < m0 && prefix < n0 && baseLines[prefix] === headLines[prefix]) {
            prefix++;
        }
        let baseEnd = m0;
        let headEnd = n0;
        while (baseEnd > prefix && headEnd > prefix && baseLines[baseEnd - 1] === headLines[headEnd - 1]) {
            baseEnd--;
            headEnd--;
        }

        const ops = [];
        for (let i = 0; i < prefix; i++) {
            ops.push({ op: " ", baseNo: i + 1, headNo: i + 1, text: headLines[i] });
        }

        const a = baseLines.slice(prefix, baseEnd);
        const b = headLines.slice(prefix, headEnd);
        const m = a.length;
        const n = b.length;

        if (m === 0) {
            for (let j = 0; j < n; j++) {
                ops.push({ op: "+", baseNo: null, headNo: prefix + j + 1, text: b[j] });
            }
        } else if (n === 0) {
            for (let i = 0; i < m; i++) {
                ops.push({ op: "-", baseNo: prefix + i + 1, headNo: null, text: a[i] });
            }
        } else {
            const maxD = Math.min(m + n, 2000);
            const offset = maxD;
            const v = new Int32Array(2 * maxD + 1);
            const trace = [];
            let foundD = -1;

            for (let d = 0; d <= maxD; d++) {
                trace.push(v.slice());
                for (let k = -d; k <= d; k += 2) {
                    let x;
                    if (k === -d || (k !== d && v[offset + k - 1] < v[offset + k + 1])) {
                        x = v[offset + k + 1];
                    } else {
                        x = v[offset + k - 1] + 1;
                    }
                    let y = x - k;
                    while (x < m && y < n && a[x] === b[y]) {
                        x++;
                        y++;
                    }
                    v[offset + k] = x;
                    if (x >= m && y >= n) {
                        foundD = d;
                        break;
                    }
                }
                if (foundD !== -1) break;
            }

            if (foundD === -1) {
                for (let i = 0; i < m; i++) {
                    ops.push({ op: "-", baseNo: prefix + i + 1, headNo: null, text: a[i] });
                }
                for (let j = 0; j < n; j++) {
                    ops.push({ op: "+", baseNo: null, headNo: prefix + j + 1, text: b[j] });
                }
            } else {
                const mid = [];
                let x = m;
                let y = n;
                for (let d = foundD; d > 0; d--) {
                    const prev = trace[d];
                    const k = x - y;
                    let prevK;
                    if (k === -d || (k !== d && prev[offset + k - 1] < prev[offset + k + 1])) {
                        prevK = k + 1;
                    } else {
                        prevK = k - 1;
                    }
                    const prevX = prev[offset + prevK];
                    const prevY = prevX - prevK;
                    while (x > prevX && y > prevY) {
                        x--;
                        y--;
                        mid.push({ op: " ", baseNo: prefix + x + 1, headNo: prefix + y + 1, text: b[y] });
                    }
                    if (x === prevX) {
                        y--;
                        mid.push({ op: "+", baseNo: null, headNo: prefix + y + 1, text: b[y] });
                    } else {
                        x--;
                        mid.push({ op: "-", baseNo: prefix + x + 1, headNo: null, text: a[x] });
                    }
                }
                while (x > 0 && y > 0) {
                    x--;
                    y--;
                    mid.push({ op: " ", baseNo: prefix + x + 1, headNo: prefix + y + 1, text: b[y] });
                }
                for (let i = mid.length - 1; i >= 0; i--) {
                    ops.push(mid[i]);
                }
            }
        }

        for (let i = baseEnd, j = headEnd; i < m0 && j < n0; i++, j++) {
            ops.push({ op: " ", baseNo: i + 1, headNo: j + 1, text: headLines[j] });
        }
        return ops;
    }

    function renderProgress() {
        const total = changedIds.length;
        let done = 0;
        changedIds.forEach(function (id) { if (isReviewed(id)) done++; });
        const barEl = root.querySelector("[data-review-progress-fill]");
        const textEl = root.querySelector("[data-review-progress-text]");
        if (barEl) barEl.style.width = total > 0 ? Math.round((done / total) * 100) + "%" : "0%";
        if (textEl) textEl.textContent = done + "/" + total + " reviewed";
    }

    function renderFunctionList() {
        const listEl = root.querySelector("[data-fn-list]");
        if (!listEl) return;
        listEl.textContent = "";

        const ids = getFilteredIds();
        if (!ids.length) {
            listEl.appendChild(el("div", "fn-empty muted", "No functions match the current filter."));
            return;
        }

        const groups = [];
        const byGroup = Object.create(null);
        ids.forEach(function (id) {
            const fn = fnMap[id];
            const gLabel = sortMode === "priority" ? priorityGroup(fn).label : fn.file;
            if (!byGroup[gLabel]) {
                byGroup[gLabel] = { label: gLabel, ids: [] };
                groups.push(byGroup[gLabel]);
            }
            byGroup[gLabel].ids.push(id);
        });

        groups.forEach(function (group) {
            const det = document.createElement("details");
            det.className = "fn-group";
            det.open = true;

            const sum = document.createElement("summary");
            sum.className = "fn-group-head";
            sum.appendChild(el("span", "fn-group-title mono", group.label));
            sum.appendChild(el("span", "fn-group-count", group.ids.length));
            det.appendChild(sum);

            const ul = el("ul", "fn-group-list");
            group.ids.forEach(function (id) {
                const fn = fnMap[id];
                const li = el("li", "fn-row" + (id === selectedId ? " selected" : "") + (isReviewed(id) ? " reviewed" : ""));
                li.dataset.fnId = id;

                const chk = el("button", "fn-check", isReviewed(id) ? "☑" : "☐");
                chk.type = "button";
                chk.title = "Toggle reviewed (Space)";
                chk.addEventListener("click", function (ev) {
                    ev.stopPropagation();
                    toggleReviewed(id);
                });
                li.appendChild(chk);

                const sym = fn.status === "added" ? "+" : fn.status === "removed" ? "−" : "~";
                li.appendChild(el("span", "fn-status " + fn.status, sym));
                li.appendChild(el("span", "fn-name mono", displayName(fn)));

                const tags = el("span", "fn-tags");
                if (fn.sigChanged) tags.appendChild(el("span", "pill purple", "Δ sig"));
                else if (fn.bodyChanged) tags.appendChild(el("span", "pill", "Δ body"));
                if (fn.capChanged) tags.appendChild(el("span", "pill orange", "Δ cap"));
                if (fn.alloc) tags.appendChild(el("span", "pill blue", "alloc"));
                if (fn.io) tags.appendChild(el("span", "pill orange", "io"));
                li.appendChild(tags);

                li.addEventListener("click", function () {
                    selectFunction(id, { pushHistory: true, edge: null });
                });
                li.addEventListener("mouseenter", function () { scheduleHoverPrefetch(id); });
                li.addEventListener("mouseleave", cancelHoverPrefetch);
                ul.appendChild(li);
            });
            det.appendChild(ul);
            listEl.appendChild(det);
        });
    }

    function findMatchingStructName(typeText) {
        if (!typeText) return null;
        const tokens = typeText.match(/[A-Za-z_][A-Za-z0-9_]*/g) || [];
        let best = null;
        for (let i = 0; i < tokens.length; i++) {
            const t = tokens[i];
            if (structMap[t]) {
                if (!best || t.length > best.length) best = t;
            }
        }
        return best;
    }

    function renderTypeButton(typeText) {
        const match = findMatchingStructName(typeText);
        if (!match) return el("span", "mono type-text", typeText || "void");
        const wrap = el("span", "type-wrap");
        const btn = el("button", "type-link mono", typeText);
        btn.type = "button";
        btn.title = "Inspect struct " + match;
        btn.addEventListener("click", function () {
            expandedStruct = expandedStruct === match ? null : match;
            renderContract(fnMap[selectedId]);
        });
        wrap.appendChild(btn);
        return wrap;
    }

    function renderInspectorHeader() {
        const hdr = root.querySelector("[data-inspector-header]");
        if (!hdr) return;
        hdr.textContent = "";

        const fn = selectedId ? fnMap[selectedId] : null;
        const nav = el("div", "insp-nav");
        const backBtn = el("button", "btn-sm", "← Back");
        backBtn.type = "button";
        backBtn.disabled = historyPos <= 0;
        backBtn.addEventListener("click", goBack);
        const fwdBtn = el("button", "btn-sm", "Forward →");
        fwdBtn.type = "button";
        fwdBtn.disabled = historyPos < 0 || historyPos >= historyStack.length - 1;
        fwdBtn.addEventListener("click", goForward);
        nav.appendChild(backBtn);
        nav.appendChild(fwdBtn);

        if (fn) {
            const revBtn = el("button", "btn-sm" + (isReviewed(fn.id) ? " active" : ""), isReviewed(fn.id) ? "☑ Reviewed" : "☐ Mark reviewed");
            revBtn.type = "button";
            revBtn.title = "Toggle reviewed (Space)";
            revBtn.addEventListener("click", function () { toggleReviewed(fn.id); });
            nav.appendChild(revBtn);
        }
        hdr.appendChild(nav);

        if (!fn) {
            hdr.appendChild(el("div", "insp-empty muted", "Select a function on the left or in a call stack to inspect its contract and source."));
            return;
        }

        const titleRow = el("div", "insp-title-row");
        titleRow.appendChild(el("h3", "insp-fn-name mono", displayName(fn)));
        if (fn.isPub) titleRow.appendChild(el("span", "pill purple", "pub"));
        const statusLabel = fn.status === "added" ? "+ Added" : fn.status === "removed" ? "− Removed" : fn.status === "modified" ? "~ Modified" : "Context";
        const statusCls = fn.status === "added" ? "green" : fn.status === "removed" ? "red" : fn.status === "modified" ? "orange" : "";
        titleRow.appendChild(el("span", "pill " + statusCls, statusLabel));
        hdr.appendChild(titleRow);

        const loc = el("div", "insp-file mono muted", fn.file + (fn.line ? " · line " + fn.line : fn.baseLine ? " · base line " + fn.baseLine : ""));
        hdr.appendChild(loc);
    }

    function renderContract(fn) {
        const host = root.querySelector("[data-inspector-contract]");
        if (!host) return;
        host.textContent = "";
        if (!fn) return;

        const grid = el("div", "contract-grid");

        // INPUTS column.
        const inCol = el("div", "contract-col");
        inCol.appendChild(el("div", "contract-label", "INPUTS"));
        const headParams = fn.params || [];
        const baseParams = fn.baseParams || [];
        const baseByName = Object.create(null);
        baseParams.forEach(function (p) { baseByName[p.name] = p; });
        const headByName = Object.create(null);
        headParams.forEach(function (p) { headByName[p.name] = p; });

        const rows = [];
        if (fn.status === "removed") {
            baseParams.forEach(function (p) { rows.push({ kind: "removed", p: p, prev: null }); });
        } else {
            headParams.forEach(function (p) {
                const prev = fn.status === "modified" ? baseByName[p.name] : null;
                if (fn.status === "modified" && !prev) {
                    rows.push({ kind: "added", p: p, prev: null });
                } else if (prev && prev.type !== p.type) {
                    rows.push({ kind: "changed", p: p, prev: prev });
                } else {
                    rows.push({ kind: "same", p: p, prev: null });
                }
            });
            if (fn.status === "modified") {
                baseParams.forEach(function (p) {
                    if (!headByName[p.name]) rows.push({ kind: "removed", p: p, prev: null });
                });
            }
        }

        if (!rows.length) {
            inCol.appendChild(el("div", "muted mono", "(none)"));
        } else {
            rows.forEach(function (r) {
                const row = el("div", "io-row " + r.kind);
                const mark = r.kind === "added" ? "+" : r.kind === "removed" ? "−" : r.kind === "changed" ? "±" : " ";
                row.appendChild(el("span", "io-mark mono", mark));
                row.appendChild(el("span", "io-pname mono", r.p.name));
                if (r.kind === "changed" && r.prev) {
                    row.appendChild(el("span", "mono muted io-old", r.prev.type + " → "));
                }
                row.appendChild(renderTypeButton(r.p.type));
                if (r.p.mut) row.appendChild(el("span", "io-hint", "mutable"));
                else if (r.p.ro) row.appendChild(el("span", "io-hint", "read-only"));
                else if (r.p.ct) row.appendChild(el("span", "io-hint", "comptime"));
                inCol.appendChild(row);
            });
        }
        grid.appendChild(inCol);

        // OUTPUT + CAPABILITIES column.
        const outCol = el("div", "contract-col");
        outCol.appendChild(el("div", "contract-label", "OUTPUT"));
        const curRet = fn.status === "removed" ? fn.baseRet : fn.ret;
        const retChanged = fn.status === "modified" && fn.baseRet !== fn.ret;
        if (retChanged) {
            const oldRow = el("div", "io-row removed");
            oldRow.appendChild(el("span", "io-mark mono", "−"));
            oldRow.appendChild(renderTypeButton(fn.baseRet || "void"));
            outCol.appendChild(oldRow);
        }
        const retRow = el("div", "io-row " + (retChanged ? "added" : fn.status === "removed" ? "removed" : "same"));
        retRow.appendChild(el("span", "io-mark mono", retChanged ? "+" : fn.status === "removed" ? "−" : " "));
        retRow.appendChild(renderTypeButton(curRet || "void"));
        if ((curRet || "").indexOf("!") !== -1) retRow.appendChild(el("span", "io-hint", "fallible"));
        outCol.appendChild(retRow);

        outCol.appendChild(el("div", "contract-label cap-label", "CAPABILITIES"));
        const caps = el("div", "cap-rows");
        let anyCap = false;
        if (fn.alloc || fn.baseAlloc) {
            anyCap = true;
            const kind = !fn.baseAlloc && fn.alloc ? "added" : fn.baseAlloc && !fn.alloc ? "removed" : fn.alloc !== fn.baseAlloc ? "changed" : "same";
            const crow = el("div", "io-row " + kind);
            crow.appendChild(el("span", "io-mark mono", kind === "added" ? "+" : kind === "removed" ? "−" : kind === "changed" ? "±" : " "));
            crow.appendChild(el("span", "pill blue", "Allocator"));
            const detail = kind === "changed" ? (fn.baseAlloc + " → " + fn.alloc) : (fn.alloc || fn.baseAlloc);
            crow.appendChild(el("span", "muted mono", detail));
            caps.appendChild(crow);
        }
        if (fn.io || fn.baseIo) {
            anyCap = true;
            const kind = !fn.baseIo && fn.io ? "added" : fn.baseIo && !fn.io ? "removed" : fn.io !== fn.baseIo ? "changed" : "same";
            const crow = el("div", "io-row " + kind);
            crow.appendChild(el("span", "io-mark mono", kind === "added" ? "+" : kind === "removed" ? "−" : kind === "changed" ? "±" : " "));
            crow.appendChild(el("span", "pill orange", "Io"));
            const detail = kind === "changed" ? (fn.baseIo + " → " + fn.io) : (fn.io || fn.baseIo);
            crow.appendChild(el("span", "muted mono", detail));
            caps.appendChild(crow);
        }
        if (!anyCap) {
            caps.appendChild(el("span", "pill green", "pure (no alloc / Io)"));
        }
        outCol.appendChild(caps);
        grid.appendChild(outCol);
        host.appendChild(grid);

        // Expandable struct drawer if user clicked a type.
        if (expandedStruct && structMap[expandedStruct]) {
            const st = structMap[expandedStruct];
            const box = el("div", "struct-expand");
            const sh = el("div", "struct-expand-head");
            sh.appendChild(el("strong", "mono", st.name));
            sh.appendChild(el("span", "muted mono", st.file + (st.line ? ":" + st.line : "")));
            const closeBtn = el("button", "btn-sm", "×");
            closeBtn.type = "button";
            closeBtn.addEventListener("click", function () {
                expandedStruct = null;
                renderContract(fn);
            });
            sh.appendChild(closeBtn);
            box.appendChild(sh);
            if (!st.members || !st.members.length) {
                box.appendChild(el("div", "muted", "No fields."));
            } else {
                st.members.forEach(function (m) {
                    const cls = m.change === "added" ? "added" : m.change === "removed" ? "removed" : m.change === "unchanged" ? "same" : "changed";
                    const mrow = el("div", "io-row " + cls);
                    const mk = cls === "added" ? "+" : cls === "removed" ? "−" : cls === "changed" ? "±" : "·";
                    mrow.appendChild(el("span", "io-mark mono", mk));
                    mrow.appendChild(el("span", "mono", m.name));
                    const info = cls === "changed" ? ((m.before || "") + " → " + (m.after || "")) : (m.after || m.before || "");
                    if (info) mrow.appendChild(el("span", "muted mono", info));
                    box.appendChild(mrow);
                });
            }
            host.appendChild(box);
        }
    }

    function renderCallSiteBanner() {
        const host = root.querySelector("[data-inspector-callsite]");
        if (!host) return;
        host.textContent = "";
        if (!activeEdge) {
            host.hidden = true;
            return;
        }
        const pairKey = activeEdge.caller + "->" + activeEdge.callee;
        const sites = sitesByPair[pairKey] || [];
        const callerFn = fnMap[activeEdge.caller];
        const calleeFn = fnMap[activeEdge.callee];
        host.hidden = false;

        const head = el("div", "callsite-head");
        head.appendChild(el("strong", "mono", (callerFn ? displayName(callerFn) : activeEdge.caller) + " → " + (calleeFn ? displayName(calleeFn) : activeEdge.callee)));
        const closeBtn = el("button", "btn-sm", "×");
        closeBtn.type = "button";
        closeBtn.addEventListener("click", function () {
            activeEdge = null;
            renderCallSiteBanner();
        });
        head.appendChild(closeBtn);
        host.appendChild(head);

        if (!sites.length) {
            host.appendChild(el("div", "muted", "No call-site details captured for this edge."));
            return;
        }

        sites.forEach(function (cs) {
            const card = el("div", "callsite-card");
            if (cs.text) {
                const pre = el("pre", "code-mini");
                pre.appendChild(highlightZigLine(cs.text));
                card.appendChild(pre);
            }
            const calleeParams = calleeFn && calleeFn.params ? calleeFn.params : [];
            const args = cs.args || [];
            const isMethodCall = cs.receiver && calleeParams.length > 0 && (calleeParams[0].name === "self" || calleeParams[0].name === "this");
            const mapped = [];
            if (isMethodCall) {
                mapped.push({ expr: cs.receiver, param: calleeParams[0] });
                for (let i = 0; i < args.length; i++) {
                    mapped.push({ expr: args[i], param: calleeParams[i + 1] || null });
                }
            } else {
                for (let i = 0; i < args.length; i++) {
                    mapped.push({ expr: args[i], param: calleeParams[i] || null });
                }
            }
            if (mapped.length) {
                const tbl = el("table", "arg-map");
                const thead = document.createElement("thead");
                const tr = document.createElement("tr");
                tr.appendChild(el("th", null, "Caller expression"));
                tr.appendChild(el("th", null, ""));
                tr.appendChild(el("th", null, "Callee parameter"));
                thead.appendChild(tr);
                tbl.appendChild(thead);
                const tbody = document.createElement("tbody");
                mapped.forEach(function (m) {
                    const row = document.createElement("tr");
                    row.appendChild(el("td", "mono", m.expr));
                    row.appendChild(el("td", "muted", "→"));
                    row.appendChild(el("td", "mono", m.param ? (m.param.name + ": " + m.param.type) : "…"));
                    tbody.appendChild(row);
                });
                tbl.appendChild(tbody);
                card.appendChild(tbl);
            }
            if (cs.result || (calleeFn && calleeFn.ret)) {
                const resLine = el("div", "callsite-result mono");
                resLine.appendChild(el("span", "muted", "RESULT  "));
                const retT = calleeFn && calleeFn.ret ? calleeFn.ret : "";
                resLine.appendChild(document.createTextNode((retT ? retT + " → " : "") + (cs.result || "expression")));
                card.appendChild(resLine);
            }
            host.appendChild(card);
        });
    }

    function buildDiffLineRow(entry, startLine) {
        const row = el("div", "code-line" + (entry.op === "+" ? " diff-add" : entry.op === "-" ? " diff-del" : ""));
        row.appendChild(el("span", "gutter", entry.baseNo ? String(startLine.base + entry.baseNo - 1) : ""));
        row.appendChild(el("span", "gutter", entry.headNo ? String(startLine.head + entry.headNo - 1) : ""));
        row.appendChild(el("span", "diff-sign", entry.op));
        const code = el("span", "code-text");
        code.appendChild(highlightZigLine(entry.text !== undefined ? entry.text : entry));
        row.appendChild(code);
        return row;
    }

    function renderCodeBlock(container, lines, startLine, mode) {
        const pre = el("div", "code-view");
        lines.forEach(function (entry, idx) {
            if (mode === "diff") {
                pre.appendChild(buildDiffLineRow(entry, startLine));
                return;
            }
            const row = el("div", "code-line");
            row.appendChild(el("span", "gutter", String(startLine + idx)));
            const code = el("span", "code-text");
            code.appendChild(highlightZigLine(entry.text !== undefined ? entry.text : entry));
            row.appendChild(code);
            pre.appendChild(row);
        });
        container.appendChild(pre);
    }

    // Split a full-file diff into visible rows and collapsed unchanged gaps.
    function buildFileDiffSegments(ops) {
        const keep = new Uint8Array(ops.length);
        let hasChange = false;
        for (let i = 0; i < ops.length; i++) {
            if (ops[i].op === " ") continue;
            hasChange = true;
            const from = Math.max(0, i - FILE_DIFF_CONTEXT);
            const to = Math.min(ops.length - 1, i + FILE_DIFF_CONTEXT);
            for (let j = from; j <= to; j++) keep[j] = 1;
        }
        if (!hasChange) keep.fill(1);
        const segments = [];
        let gapIndex = 0;
        let i = 0;
        while (i < ops.length) {
            if (keep[i]) {
                segments.push({ type: "row", idx: i });
                i++;
                continue;
            }
            const start = i;
            while (i < ops.length && !keep[i]) i++;
            segments.push({ type: "gap", start: start, end: i, index: gapIndex++ });
        }
        return segments;
    }

    function renderFileDiff(container, ops, startLine, file) {
        const pre = el("div", "code-view");
        const segments = buildFileDiffSegments(ops);
        const stateKey = file ? file.path + ":" + file.hash : "__file__";
        let gapStates = fileDiffExpansion[stateKey];
        if (!gapStates) {
            gapStates = Object.create(null);
            fileDiffExpansion[stateKey] = gapStates;
        }

        function render() {
            pre.textContent = "";
            segments.forEach(function (seg) {
                if (seg.type === "row") {
                    pre.appendChild(buildDiffLineRow(ops[seg.idx], startLine));
                } else {
                    renderGap(seg);
                }
            });
        }

        function renderGap(seg) {
            const gapLen = seg.end - seg.start;
            let st = gapStates[seg.index];
            if (!st) {
                st = { down: 0, up: 0 };
                gapStates[seg.index] = st;
            }
            const down = Math.max(0, Math.min(gapLen, st.down || 0));
            const up = Math.max(0, Math.min(gapLen - down, st.up || 0));
            st.down = down;
            st.up = up;

            for (let i = seg.start; i < seg.start + down; i++) {
                pre.appendChild(buildDiffLineRow(ops[i], startLine));
            }
            const hiddenStart = seg.start + down;
            const hiddenEnd = seg.end - up;
            if (hiddenEnd > hiddenStart) {
                pre.appendChild(renderGapExpander(seg, hiddenEnd - hiddenStart, st));
            }
            for (let i = seg.end - up; i < seg.end; i++) {
                pre.appendChild(buildDiffLineRow(ops[i], startLine));
            }
        }

        function renderGapExpander(seg, remaining, st) {
            const gapLen = seg.end - seg.start;
            const bar = el("div", "diff-expand");
            const inner = el("div", "diff-expand-inner");
            const canExpandDown = seg.start > 0;
            const canExpandUp = seg.end < ops.length;
            const step = Math.min(FILE_EXPAND_STEP, remaining);
            const lineWord = step === 1 ? "line" : "lines";

            if (canExpandDown) {
                const btn = el("button", "diff-expand-btn");
                btn.type = "button";
                btn.title = "Show " + step + " more unchanged " + lineWord + " below";
                btn.appendChild(el("span", "diff-expand-chev", "▾"));
                btn.appendChild(document.createTextNode("Expand down"));
                btn.addEventListener("click", function () {
                    if (remaining <= FILE_EXPAND_STEP) {
                        st.down = gapLen - st.up;
                    } else {
                        st.down += FILE_EXPAND_STEP;
                    }
                    render();
                });
                inner.appendChild(btn);
            }

            inner.appendChild(el("span", "diff-expand-count", remaining + " unchanged line" + (remaining === 1 ? "" : "s") + " hidden"));

            if (canExpandUp) {
                const btn = el("button", "diff-expand-btn");
                btn.type = "button";
                btn.title = "Show " + step + " more unchanged " + lineWord + " above";
                btn.appendChild(el("span", "diff-expand-chev", "▴"));
                btn.appendChild(document.createTextNode("Expand up"));
                btn.addEventListener("click", function () {
                    if (remaining <= FILE_EXPAND_STEP) {
                        st.up = gapLen - st.down;
                    } else {
                        st.up += FILE_EXPAND_STEP;
                    }
                    render();
                });
                inner.appendChild(btn);
            }

            const allBtn = el("button", "diff-expand-all", "Expand all");
            allBtn.type = "button";
            allBtn.title = "Show all " + remaining + " hidden unchanged line" + (remaining === 1 ? "" : "s");
            allBtn.addEventListener("click", function () {
                st.down = gapLen;
                st.up = 0;
                render();
            });
            inner.appendChild(allBtn);
            bar.appendChild(inner);
            return bar;
        }

        render();
        container.appendChild(pre);
    }

    function renderReferences(container, fn) {
        const callers = sitesByCallee[fn.id] || [];
        const callees = sitesByCaller[fn.id] || [];

        function renderGroup(title, list, isCallerList) {
            container.appendChild(el("h4", "ref-heading", title + " (" + list.length + ")"));
            if (!list.length) {
                container.appendChild(el("div", "muted", "None resolved."));
                return;
            }
            list.forEach(function (cs) {
                const otherId = isCallerList ? cs.caller : cs.callee;
                const other = fnMap[otherId];
                const item = el("div", "ref-item");
                const top = el("div", "ref-item-top");
                const edgeCls = cs.edge === "added" ? "green" : cs.edge === "removed" ? "red" : "";
                const edgeLbl = cs.edge === "added" ? "+" : cs.edge === "removed" ? "−" : "·";
                top.appendChild(el("span", "pill " + edgeCls, edgeLbl));

                const link = el("button", "ref-link mono", other ? displayName(other) : otherId);
                link.type = "button";
                link.addEventListener("click", function () {
                    if (other) selectFunction(otherId, { pushHistory: true, edge: { caller: cs.caller, callee: cs.callee } });
                });
                top.appendChild(link);
                if (other) top.appendChild(el("span", "muted mono", other.file + ":" + cs.line));
                item.appendChild(top);

                if (cs.text) {
                    const pre = el("pre", "code-mini");
                    pre.appendChild(highlightZigLine(cs.text));
                    item.appendChild(pre);
                }
                if (cs.result) {
                    item.appendChild(el("div", "muted mono ref-res", "result: " + cs.result));
                }
                container.appendChild(item);
            });
        }

        renderGroup("Callers", callers, true);
        renderGroup("Callees", callees, false);
    }

    function updateSourceTabsUI() {
        root.querySelectorAll("[data-src-tab]").forEach(function (btn) {
            btn.classList.toggle("active", btn.getAttribute("data-src-tab") === sourceView);
        });
    }

    function renderSourceBody() {
        const body = root.querySelector("[data-inspector-source]");
        if (!body) return;
        body.textContent = "";
        updateSourceTabsUI();

        const fn = selectedId ? fnMap[selectedId] : null;
        if (!fn) return;

        if (sourceView === "refs") {
            renderReferences(body, fn);
            return;
        }

        const seq = ++selectionSeq;
        const needHead = (sourceView === "head" || sourceView === "diff") && !!fn.headChunk;
        const needBase = (sourceView === "base" || sourceView === "diff") && !!fn.baseChunk;

        if (!needHead && !needBase) {
            body.appendChild(el("div", "muted insp-msg", "No source span available for this view."));
            return;
        }

        const needLoad = (needHead && !chunkCache[fn.headChunk]) || (needBase && !chunkCache[fn.baseChunk]);
        if (needLoad) {
            body.appendChild(el("div", "muted insp-msg", "Loading source…"));
        }

        Promise.all([
            needHead ? loadChunk(fn.headChunk) : Promise.resolve(null),
            needBase ? loadChunk(fn.baseChunk) : Promise.resolve(null),
        ]).then(function (results) {
            if (seq !== selectionSeq) return; // stale response guard
            body.textContent = "";
            const headSpan = results[0] ? results[0][fn.id] : null;
            const baseSpan = results[1] ? results[1][fn.id] : null;

            if (sourceView === "head") {
                if (!headSpan) {
                    body.appendChild(el("div", "muted insp-msg", "Function does not exist in head."));
                    return;
                }
                renderCodeBlock(body, headSpan.c.split("\n"), headSpan.s || 1, "single");
                if (headSpan.t) body.appendChild(el("div", "muted insp-msg", "Truncated large function snippet."));
            } else if (sourceView === "base") {
                if (!baseSpan) {
                    body.appendChild(el("div", "muted insp-msg", "Function did not exist in base."));
                    return;
                }
                renderCodeBlock(body, baseSpan.c.split("\n"), baseSpan.s || 1, "single");
                if (baseSpan.t) body.appendChild(el("div", "muted insp-msg", "Truncated large function snippet."));
            } else {
                const baseLines = baseSpan ? baseSpan.c.split("\n") : [];
                const headLines = headSpan ? headSpan.c.split("\n") : [];
                const ops = computeLineDiff(baseLines, headLines);
                renderCodeBlock(body, ops, { base: baseSpan ? baseSpan.s : 1, head: headSpan ? headSpan.s : 1 }, "diff");
                if ((headSpan && headSpan.t) || (baseSpan && baseSpan.t)) {
                    body.appendChild(el("div", "muted insp-msg", "Truncated large function snippet."));
                }
            }
            // Prefetch the opposite side if we only loaded one.
            if (fn.headChunk && !chunkCache[fn.headChunk]) loadChunk(fn.headChunk).catch(function () {});
            if (fn.baseChunk && !chunkCache[fn.baseChunk]) loadChunk(fn.baseChunk).catch(function () {});
        }).catch(function (err) {
            if (seq !== selectionSeq) return;
            body.textContent = "";
            const box = el("div", "insp-error");
            box.appendChild(el("div", null, err && err.message ? err.message : "Could not load source chunk."));
            const retry = el("button", "btn-sm", "Retry");
            retry.type = "button";
            retry.addEventListener("click", renderSourceBody);
            box.appendChild(retry);
            body.appendChild(box);
        });
    }

    function selectFunction(id, opts) {
        if (!id || !fnMap[id]) return;
        const options = opts || {};
        selectedId = id;
        expandedStruct = null;
        activeEdge = options.edge || null;

        const fn = fnMap[id];
        // Keep the selected code view (diff/head/base/refs) across
        // function-to-function navigation; only an explicit
        // options.view, the source tabs, or the d/h/b/r keys change it.
        if (options.view) {
            sourceView = options.view;
        }

        if (options.pushHistory) {
            historyStack = historyStack.slice(0, historyPos + 1);
            if (historyStack[historyStack.length - 1] !== id) {
                historyStack.push(id);
                historyPos = historyStack.length - 1;
            }
        }

        if (options.updateHash !== false) {
            try {
                window.history.replaceState(null, "", "#fn-" + encodeURIComponent(id));
            } catch (_) {}
        }

        renderFunctionList();
        renderInspectorHeader();
        renderContract(fn);
        renderCallSiteBanner();
        renderSourceBody();
        scheduleIdlePrefetch();

        const row = root.querySelector('.fn-row[data-fn-id="' + CSS.escape(id) + '"]');
        if (row && row.scrollIntoView) {
            row.scrollIntoView({ block: "nearest" });
        }
    }

    function goBack() {
        if (historyPos <= 0) return;
        historyPos -= 1;
        selectFunction(historyStack[historyPos], { pushHistory: false });
    }

    function goForward() {
        if (historyPos < 0 || historyPos >= historyStack.length - 1) return;
        historyPos += 1;
        selectFunction(historyStack[historyPos], { pushHistory: false });
    }

    function stepSelection(delta) {
        const list = getFilteredIds();
        if (!list.length) return;
        const idx = selectedId ? list.indexOf(selectedId) : -1;
        const nextIdx = idx === -1 ? 0 : Math.max(0, Math.min(list.length - 1, idx + delta));
        selectFunction(list[nextIdx], { pushHistory: true });
    }

    function setMainTab(tabId) {
        activeTab = tabId;
        root.querySelectorAll("[data-ws-tab]").forEach(function (btn) {
            btn.classList.toggle("active", btn.getAttribute("data-ws-tab") === tabId);
        });
        const isSplitTab = tabId === "functions" || tabId === "stacks" || tabId === "removed";
        root.querySelectorAll("[data-ws-panel]").forEach(function (panel) {
            const pid = panel.getAttribute("data-ws-panel");
            if (panel.hasAttribute("data-ws-split-host")) {
                panel.classList.toggle("active", isSplitTab);
            } else {
                panel.classList.toggle("active", pid === tabId);
            }
        });
        if (isSplitTab) {
            root.querySelectorAll("[data-left-pane]").forEach(function (lp) {
                lp.classList.toggle("active", lp.getAttribute("data-left-pane") === tabId);
            });
        }
    }

    // Keep graph layout and downloads off the review path until requested.
    const views = root.querySelector("[data-dep-views]");
    views.addEventListener("click", function (event) {
        const button = event.target.closest("[data-view]");
        if (!button) return;
        views.querySelectorAll("button").forEach(b => b.setAttribute("aria-pressed", b === button));
        root.querySelectorAll("[data-dep-view]").forEach(panel => {
            panel.hidden = panel.dataset.depView !== button.dataset.view;
        });
        if (button.dataset.view === "graph") loadDependencyGraphIfNeeded();
    });

    const imports = root.querySelector("[data-import-filter]");
    if (imports) {
        const query = imports.querySelector("input");
        const filter = function () {
            const kind = imports.querySelector('[aria-pressed="true"]').dataset.kind;
            const q = query.value.trim().toLowerCase();
            let matches = 0;
            root.querySelectorAll(".dep-map").forEach(group => {
                const fromMatches = group.firstElementChild.textContent.toLowerCase().includes(q);
                let visible = false;
                group.querySelectorAll(".dep-target").forEach(target => {
                    target.hidden = (kind !== "all" && !target.classList.contains(kind)) ||
                        (!fromMatches && !target.lastElementChild.textContent.toLowerCase().includes(q));
                    if (!target.hidden) visible = true;
                });
                group.hidden = !visible;
                if (visible) matches++;
            });
            root.querySelector("[data-no-imports]").hidden = matches > 0;
        };
        query.addEventListener("input", filter);
        imports.querySelectorAll("button").forEach(button => {
            button.addEventListener("click", function () {
                imports.querySelectorAll("button").forEach(b => b.setAttribute("aria-pressed", b === button));
                filter();
            });
        });
    }

    root.querySelectorAll(".stack-tools").forEach(tools => {
        const pane = tools.closest("[data-left-pane]");
        const nodes = Array.from(pane.querySelectorAll(".tree-node"));
        const search = tools.querySelector("input");
        let saved = null;
        tools.querySelector("[data-fold]").onclick = () => nodes.forEach(node => node.open = false);
        tools.querySelector("[data-unfold]").onclick = () => nodes.forEach(node => node.open = true);
        search.addEventListener("input", function () {
            const q = search.value.trim().toLowerCase();
            if (q && !saved) saved = new Set(nodes.filter(node => node.open));
            // Visit children first so each match reveals its entire path.
            for (let i = nodes.length - 1; i >= 0; i--) {
                const node = nodes[i];
                const childMatch = q && node.querySelector(":scope > .tree-body > ul > li:not([hidden])");
                node.parentElement.hidden = !!q && !childMatch && !node.firstElementChild.textContent.toLowerCase().includes(q);
                if (saved) node.open = !!childMatch || saved.has(node);
            }
            if (!q) saved = null;
        });
    });

    // Wire top-level tabs.
    root.querySelectorAll("[data-ws-tab]").forEach(function (btn) {
        btn.addEventListener("click", function () {
            setMainTab(btn.getAttribute("data-ws-tab"));
        });
    });

    // Wire source tabs.
    root.querySelectorAll("[data-src-tab]").forEach(function (btn) {
        btn.addEventListener("click", function () {
            sourceView = btn.getAttribute("data-src-tab");
            renderSourceBody();
        });
    });

    // Wire filters & search.
    const searchInput = root.querySelector("[data-fn-search]");
    if (searchInput) {
        searchInput.addEventListener("input", function (e) {
            searchQuery = e.target.value || "";
            renderFunctionList();
        });
    }
    const filterSel = root.querySelector("[data-fn-filter]");
    if (filterSel) {
        filterSel.addEventListener("change", function (e) {
            filterMode = e.target.value || "all";
            renderFunctionList();
        });
    }
    const sortSel = root.querySelector("[data-fn-sort]");
    if (sortSel) {
        sortSel.addEventListener("change", function (e) {
            sortMode = e.target.value || "file";
            renderFunctionList();
        });
    }

    const prevBtn = root.querySelector("[data-prev-fn]");
    if (prevBtn) prevBtn.addEventListener("click", function () { stepSelection(-1); });
    const nextBtn = root.querySelector("[data-next-fn]");
    if (nextBtn) nextBtn.addEventListener("click", function () { stepSelection(1); });

    // Wire clickable function nodes and arrows in call stacks & tables.
    root.querySelectorAll("[data-inspect-fn]").forEach(function (node) {
        const fnId = node.getAttribute("data-inspect-fn");
        node.addEventListener("click", function (ev) {
            ev.stopPropagation();
            ev.preventDefault();
            selectFunction(fnId, { pushHistory: true });
        });
        node.addEventListener("mouseenter", function () { scheduleHoverPrefetch(fnId); });
        node.addEventListener("mouseleave", cancelHoverPrefetch);
    });

    root.querySelectorAll("[data-inspect-edge-caller]").forEach(function (arrow) {
        const caller = arrow.getAttribute("data-inspect-edge-caller");
        const callee = arrow.getAttribute("data-inspect-edge-callee");
        arrow.addEventListener("click", function (ev) {
            ev.stopPropagation();
            ev.preventDefault();
            selectFunction(callee, { pushHistory: true, edge: { caller: caller, callee: callee } });
        });
    });

    // Resizable split pane divider.
    const split = root.querySelector("[data-split-pane]");
    const divider = root.querySelector("[data-split-divider]");
    if (split && divider) {
        try {
            const savedPct = parseFloat(window.localStorage.getItem(splitKey) || "");
            if (savedPct >= 22 && savedPct <= 60) {
                split.style.setProperty("--left-pct", savedPct + "%");
            }
        } catch (_) {}

        let dragging = false;
        divider.addEventListener("pointerdown", function (e) {
            dragging = true;
            divider.setPointerCapture(e.pointerId);
            split.classList.add("resizing");
        });
        divider.addEventListener("pointermove", function (e) {
            if (!dragging) return;
            const rect = split.getBoundingClientRect();
            if (rect.width <= 0) return;
            const pct = Math.max(22, Math.min(60, ((e.clientX - rect.left) / rect.width) * 100));
            split.style.setProperty("--left-pct", pct.toFixed(1) + "%");
            try { window.localStorage.setItem(splitKey, pct.toFixed(1)); } catch (_) {}
        });
        function endDrag() {
            if (!dragging) return;
            dragging = false;
            split.classList.remove("resizing");
        }
        divider.addEventListener("pointerup", endDrag);
        divider.addEventListener("pointercancel", endDrag);
    }

    // --- GitHub-style complete Files tab ---
    function isFileViewed(file) {
        return fileViewed[file.path] === file.hash;
    }

    function getFilteredFiles() {
        const q = fileSearchQuery.trim().toLowerCase();
        return diffFiles.filter(function (f) {
            if (fileFilterMode === "unviewed" && isFileViewed(f)) return false;
            if (fileFilterMode === "added" && f.status !== "added") return false;
            if (fileFilterMode === "modified" && f.status !== "modified") return false;
            if (fileFilterMode === "removed" && f.status !== "removed") return false;
            if (q && f.path.toLowerCase().indexOf(q) === -1) return false;
            return true;
        });
    }

    function updateFilesViewedStat() {
        const statEl = root.querySelector("[data-files-viewed-stat]");
        if (!statEl) return;
        let done = 0;
        diffFiles.forEach(function (f) { if (isFileViewed(f)) done++; });
        statEl.textContent = done + "/" + diffFiles.length + " viewed";
    }

    function buildFileTree(files) {
        const rootNode = { name: "", dirs: Object.create(null), files: [] };
        files.forEach(function (f) {
            const parts = f.path.split("/");
            let cur = rootNode;
            for (let i = 0; i < parts.length - 1; i++) {
                const seg = parts[i];
                if (!cur.dirs[seg]) {
                    cur.dirs[seg] = { name: seg, dirs: Object.create(null), files: [] };
                }
                cur = cur.dirs[seg];
            }
            cur.files.push({ file: f, basename: parts[parts.length - 1] });
        });
        return rootNode;
    }

    function renderFileTreeNode(node, container) {
        const dirNames = Object.keys(node.dirs).sort();
        dirNames.forEach(function (dName) {
            let cur = node.dirs[dName];
            let label = cur.name;
            while (cur.files.length === 0) {
                const subNames = Object.keys(cur.dirs);
                if (subNames.length !== 1) break;
                cur = cur.dirs[subNames[0]];
                label += "/" + cur.name;
            }
            const det = document.createElement("details");
            det.className = "ft-dir";
            det.open = true;
            const sum = document.createElement("summary");
            sum.className = "ft-dir-head mono";
            sum.textContent = label;
            det.appendChild(sum);
            const children = el("div", "ft-children");
            renderFileTreeNode(cur, children);
            det.appendChild(children);
            container.appendChild(det);
        });

        node.files.forEach(function (entry) {
            const f = entry.file;
            const viewed = isFileViewed(f);
            const btn = el("button", "ft-file" + (f.path === activeFilePath ? " active" : "") + (viewed ? " viewed" : ""));
            btn.type = "button";
            btn.title = f.path;
            btn.dataset.treeFile = f.path;

            const sym = f.status === "added" ? "+" : f.status === "removed" ? "−" : "~";
            btn.appendChild(el("span", "fn-status " + f.status, sym));
            btn.appendChild(el("span", "ft-name mono", entry.basename));

            const stat = el("span", "ft-stat mono");
            if (f.added > 0) stat.appendChild(el("span", "add", "+" + f.added));
            if (f.removed > 0) stat.appendChild(el("span", "del", "−" + f.removed));
            btn.appendChild(stat);
            btn.appendChild(el("span", "ft-check", viewed ? "✓" : ""));

            btn.addEventListener("click", function () {
                jumpToFile(f.path);
            });
            container.appendChild(btn);
        });
    }

    function renderFilesSidebar() {
        const treeEl = root.querySelector("[data-files-tree]");
        if (!treeEl) return;
        treeEl.textContent = "";
        updateFilesViewedStat();

        const list = getFilteredFiles();
        if (!list.length) {
            treeEl.appendChild(el("div", "fn-empty muted", diffFiles.length ? "No files match the current filter." : "No changed files."));
            return;
        }
        const tree = buildFileTree(list);
        renderFileTreeNode(tree, treeEl);
    }

    function ensureFileCardLoaded(file, card) {
        if (!card || fileRendered[file.path] || fileLoading[file.path]) return;
        const body = card.querySelector("[data-file-body]");
        if (!body) return;

        if (!file.chunk) {
            body.textContent = "";
            body.appendChild(el("div", "file-card-msg", "No file source captured."));
            fileRendered[file.path] = true;
            return;
        }

        if (!chunkCache[file.chunk]) {
            body.textContent = "";
            body.appendChild(el("div", "file-card-msg", "Loading complete file…"));
        }

        fileLoading[file.path] = true;
        loadChunk(file.chunk).then(function (chunkData) {
            delete fileLoading[file.path];
            if (!body.isConnected) return;
            body.textContent = "";
            const baseText = chunkData && chunkData.base !== null && chunkData.base !== undefined ? chunkData.base : "";
            const headText = chunkData && chunkData.head !== null && chunkData.head !== undefined ? chunkData.head : "";
            const baseLines = splitFileLines(baseText);
            const headLines = splitFileLines(headText);
            if (baseLines.length === 0 && headLines.length === 0) {
                body.appendChild(el("div", "file-card-msg", "Empty file."));
            } else {
                const ops = computeLineDiff(baseLines, headLines);
                renderFileDiff(body, ops, { base: 1, head: 1 }, file);
            }
            fileRendered[file.path] = true;
        }).catch(function (err) {
            delete fileLoading[file.path];
            if (!body.isConnected) return;
            body.textContent = "";
            const box = el("div", "insp-error");
            box.appendChild(el("div", null, err && err.message ? err.message : "Could not load file source."));
            const retry = el("button", "btn-sm", "Retry");
            retry.type = "button";
            retry.addEventListener("click", function () { ensureFileCardLoaded(file, card); });
            box.appendChild(retry);
            body.appendChild(box);
        });
    }

    function setFileCardCollapsed(file, card, collapsed) {
        fileCollapsed[file.path] = collapsed;
        card.classList.toggle("collapsed", collapsed);
        const toggleBtn = card.querySelector("[data-file-toggle]");
        if (toggleBtn) toggleBtn.textContent = collapsed ? "▸" : "▾";
        if (!collapsed) {
            ensureFileCardLoaded(file, card);
        }
    }

    function toggleFileViewed(file, card, viewed) {
        if (viewed) {
            fileViewed[file.path] = file.hash;
        } else {
            delete fileViewed[file.path];
        }
        saveFileViews(fileViewed);
        if (card) {
            const lbl = card.querySelector(".file-viewed-label");
            if (lbl) lbl.classList.toggle("viewed", viewed);
            setFileCardCollapsed(file, card, viewed);
        }
        if (fileFilterMode === "unviewed") {
            renderFilesTab();
        } else {
            renderFilesSidebar();
        }
    }

    function jumpToFile(path) {
        activeFilePath = path;
        root.querySelectorAll(".ft-file").forEach(function (b) {
            b.classList.toggle("active", b.dataset.treeFile === path);
        });
        const card = root.querySelector('.file-card[data-file-path="' + CSS.escape(path) + '"]');
        if (card) {
            const file = diffFiles.find(function (f) { return f.path === path; });
            if (file && fileCollapsed[path]) {
                setFileCardCollapsed(file, card, false);
            } else if (file) {
                ensureFileCardLoaded(file, card);
            }
            card.scrollIntoView({ behavior: "smooth", block: "start" });
        }
        try {
            window.history.replaceState(null, "", "#file-" + encodeURIComponent(path));
        } catch (_) {}
    }

    function renderFilesStack() {
        const stackEl = root.querySelector("[data-files-stack]");
        const summaryEl = root.querySelector("[data-files-summary]");
        if (!stackEl) return;

        if (fileObserver) {
            fileObserver.disconnect();
            fileObserver = null;
        }
        stackEl.textContent = "";
        Object.keys(fileRendered).forEach(function (k) { delete fileRendered[k]; });
        Object.keys(fileLoading).forEach(function (k) { delete fileLoading[k]; });

        const list = getFilteredFiles();
        let totalAdded = 0;
        let totalRemoved = 0;
        list.forEach(function (f) {
            totalAdded += f.added || 0;
            totalRemoved += f.removed || 0;
        });

        if (summaryEl) {
            summaryEl.textContent = "";
            summaryEl.appendChild(el("strong", null, String(list.length)));
            summaryEl.appendChild(document.createTextNode(list.length === 1 ? " changed file  " : " changed files  "));
            const ds = el("span", "file-diffstat mono");
            ds.appendChild(el("span", "add", "+" + totalAdded));
            ds.appendChild(el("span", "del", "−" + totalRemoved));
            summaryEl.appendChild(ds);
        }

        if (!list.length) {
            stackEl.appendChild(el("div", "file-card-msg", diffFiles.length ? "No files match the current filter." : "No changed files detected."));
            return;
        }

        const fileByPath = Object.create(null);
        list.forEach(function (f) { fileByPath[f.path] = f; });

        if (window.IntersectionObserver) {
            fileObserver = new IntersectionObserver(function (entries) {
                entries.forEach(function (entry) {
                    if (!entry.isIntersecting) return;
                    const card = entry.target;
                    const path = card.dataset.filePath;
                    const f = fileByPath[path];
                    if (f && !fileCollapsed[path]) {
                        ensureFileCardLoaded(f, card);
                        if (fileObserver) fileObserver.unobserve(card);
                    }
                });
            }, { rootMargin: "600px 0px" });
        }

        list.forEach(function (f, idx) {
            const collapsed = !!fileCollapsed[f.path];
            const viewed = isFileViewed(f);
            const card = el("section", "file-card" + (collapsed ? " collapsed" : ""));
            card.dataset.filePath = f.path;

            const head = el("div", "file-card-head");
            const toggleBtn = el("button", "file-toggle", collapsed ? "▸" : "▾");
            toggleBtn.type = "button";
            toggleBtn.title = "Collapse / expand file";
            toggleBtn.setAttribute("data-file-toggle", "");
            toggleBtn.addEventListener("click", function () {
                setFileCardCollapsed(f, card, !fileCollapsed[f.path]);
            });
            head.appendChild(toggleBtn);

            const statusCls = f.status === "added" ? "green" : f.status === "removed" ? "red" : "orange";
            const statusLbl = f.status === "added" ? "+ Added" : f.status === "removed" ? "− Removed" : "~ Modified";
            head.appendChild(el("span", "pill " + statusCls, statusLbl));
            head.appendChild(el("span", "file-path mono", f.path));

            const ds = el("span", "file-diffstat mono");
            if (f.added > 0) ds.appendChild(el("span", "add", "+" + f.added));
            if (f.removed > 0) ds.appendChild(el("span", "del", "−" + f.removed));
            head.appendChild(ds);

            const vLabel = el("label", "file-viewed-label" + (viewed ? " viewed" : ""));
            const vBox = document.createElement("input");
            vBox.type = "checkbox";
            vBox.checked = viewed;
            vBox.addEventListener("change", function () {
                toggleFileViewed(f, card, vBox.checked);
            });
            vLabel.appendChild(vBox);
            vLabel.appendChild(document.createTextNode("Viewed"));
            head.appendChild(vLabel);
            card.appendChild(head);

            const body = el("div", "file-card-body");
            body.setAttribute("data-file-body", "");
            card.appendChild(body);
            stackEl.appendChild(card);

            if (!collapsed) {
                if (idx < 3 || !fileObserver || (f.chunk && chunkCache[f.chunk])) {
                    ensureFileCardLoaded(f, card);
                } else {
                    fileObserver.observe(card);
                }
            }
        });
    }

    function renderFilesTab() {
        renderFilesSidebar();
        renderFilesStack();
    }

    const filesSearchInput = root.querySelector("[data-files-search]");
    if (filesSearchInput) {
        filesSearchInput.addEventListener("input", function (e) {
            fileSearchQuery = e.target.value || "";
            renderFilesTab();
        });
    }
    const filesFilterSel = root.querySelector("[data-files-filter]");
    if (filesFilterSel) {
        filesFilterSel.addEventListener("change", function (e) {
            fileFilterMode = e.target.value || "all";
            renderFilesTab();
        });
    }
    const expandAllBtn = root.querySelector("[data-files-expand-all]");
    if (expandAllBtn) {
        expandAllBtn.addEventListener("click", function () {
            const list = getFilteredFiles();
            list.forEach(function (f) {
                const card = root.querySelector('.file-card[data-file-path="' + CSS.escape(f.path) + '"]');
                if (card) setFileCardCollapsed(f, card, false);
                else fileCollapsed[f.path] = false;
            });
        });
    }
    const collapseAllBtn = root.querySelector("[data-files-collapse-all]");
    if (collapseAllBtn) {
        collapseAllBtn.addEventListener("click", function () {
            const list = getFilteredFiles();
            list.forEach(function (f) {
                const card = root.querySelector('.file-card[data-file-path="' + CSS.escape(f.path) + '"]');
                if (card) setFileCardCollapsed(f, card, true);
                else fileCollapsed[f.path] = true;
            });
        });
    }

    // Keyboard shortcuts.
    document.addEventListener("keydown", function (e) {
        if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
            e.preventDefault();
            if (activeTab === "files" && filesSearchInput) {
                filesSearchInput.focus();
                filesSearchInput.select();
            } else if (searchInput) {
                setMainTab("functions");
                searchInput.focus();
                searchInput.select();
            }
            return;
        }
        const tag = (document.activeElement && document.activeElement.tagName || "").toLowerCase();
        if (tag === "input" || tag === "textarea" || tag === "select") {
            if (e.key === "Escape") document.activeElement.blur();
            return;
        }
        if (e.metaKey || e.ctrlKey || e.altKey) return;
        const k = e.key.toLowerCase();
        if (k === "/") {
            e.preventDefault();
            if (activeTab === "files" && filesSearchInput) {
                filesSearchInput.focus();
            } else if (searchInput) {
                setMainTab("functions");
                searchInput.focus();
            }
            return;
        }
        const isSplitTab = activeTab === "functions" || activeTab === "stacks" || activeTab === "removed";
        if (!isSplitTab) return;
        if (k === "j") { e.preventDefault(); stepSelection(1); }
        else if (k === "k") { e.preventDefault(); stepSelection(-1); }
        else if (e.key === " ") {
            if (tag === "button" || tag === "summary") return;
            if (selectedId) {
                e.preventDefault();
                toggleReviewed(selectedId);
            }
        } else if (k === "d") { sourceView = "diff"; renderSourceBody(); }
        else if (k === "h") { sourceView = "head"; renderSourceBody(); }
        else if (k === "b") { sourceView = "base"; renderSourceBody(); }
        else if (k === "r") { sourceView = "refs"; renderSourceBody(); }
        else if (e.key === "[") { goBack(); }
        else if (e.key === "]") { goForward(); }
        else if (e.key === "Escape") {
            if (activeEdge) { activeEdge = null; renderCallSiteBanner(); }
            else if (expandedStruct) { expandedStruct = null; renderContract(fnMap[selectedId]); }
            else { goBack(); }
        }
    });

    // Initial render & deep-link support (#file-... and #fn-...).
    renderProgress();
    renderFunctionList();
    renderFilesTab();

    let hashFnId = null;
    let hashFilePath = null;
    if (window.location.hash && window.location.hash.indexOf("#fn-") === 0) {
        try {
            const decoded = decodeURIComponent(window.location.hash.slice(4));
            if (fnMap[decoded]) hashFnId = decoded;
        } catch (_) {}
    } else if (window.location.hash && window.location.hash.indexOf("#file-") === 0) {
        try {
            const decoded = decodeURIComponent(window.location.hash.slice(6));
            if (diffFiles.some(function (f) { return f.path === decoded; })) hashFilePath = decoded;
        } catch (_) {}
    }

    const initialId = hashFnId || (changedIds.length > 0 ? changedIds[0] : null);
    if (initialId) {
        selectFunction(initialId, { pushHistory: true, updateHash: !!hashFnId });
    } else {
        renderInspectorHeader();
    }

    if (hashFnId) {
        setMainTab("functions");
    } else {
        setMainTab("files");
        if (hashFilePath) {
            jumpToFile(hashFilePath);
        }
    }
})();
