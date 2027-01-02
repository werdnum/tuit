import { html, raw } from "hono/html";

export type Html = ReturnType<typeof html>;

/** A page's position in the change feed and the server time it was rendered (ms). */
export interface LiveMark {
  cursor: string;
  at: number;
}

export type Tab = "now" | "tasks" | "queues" | "feed" | null;

export interface Flash {
  text: string;
  kind: "info" | "error";
}

const CSS = `
:root {
  color-scheme: light dark;
  --bg: #f2f2f7;
  --card: #ffffff;
  --text: #1c1c1e;
  --muted: #6e6e73;
  --line: rgba(60, 60, 67, 0.18);
  --accent: #1f7a68;
  --accent-soft: rgba(31, 122, 104, 0.12);
  --on-accent: #ffffff;
  --urgent: #b4460f;
  --urgent-soft: rgba(212, 98, 26, 0.12);
  --danger: #c0352b;
  --danger-soft: rgba(192, 53, 43, 0.12);
  --blue: #1a6bc4;
  --blue-soft: rgba(26, 107, 196, 0.12);
  --indigo: #5856d6;
  --indigo-soft: rgba(88, 86, 214, 0.12);
  --muted-soft: rgba(110, 110, 115, 0.12);
  --agent: #6b4fbb;
  --agent-soft: rgba(107, 79, 187, 0.12);
  --tabbar: rgba(249, 249, 251, 0.92);
  --seg-track: rgba(118, 118, 128, 0.12);
  --seg-thumb: #ffffff;
  --radius: 14px;
  --tap: 44px;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #000000;
    --card: #1c1c1e;
    --text: #f2f2f7;
    --muted: #98989f;
    --line: rgba(84, 84, 88, 0.6);
    --accent: #4cc3a8;
    --accent-soft: rgba(76, 195, 168, 0.16);
    --on-accent: #00241c;
    --urgent: #ff9f5a;
    --urgent-soft: rgba(255, 159, 90, 0.14);
    --danger: #ff6b61;
    --danger-soft: rgba(255, 107, 97, 0.16);
    --blue: #5ca8ff;
    --blue-soft: rgba(92, 168, 255, 0.16);
    --indigo: #8f8dff;
    --indigo-soft: rgba(143, 141, 255, 0.16);
    --muted-soft: rgba(152, 152, 159, 0.18);
    --agent: #b9a6ff;
    --agent-soft: rgba(185, 166, 255, 0.16);
    --tabbar: rgba(22, 22, 24, 0.92);
    --seg-track: rgba(118, 118, 128, 0.24);
    --seg-thumb: #636366;
  }
}
* { box-sizing: border-box; }
html { -webkit-text-size-adjust: 100%; background: var(--bg); }
body {
  margin: 0;
  background: var(--bg);
  color: var(--text);
  font: 17px/1.4 -apple-system, BlinkMacSystemFont, system-ui, "Segoe UI", sans-serif;
  -webkit-tap-highlight-color: transparent;
  padding: 0 max(16px, env(safe-area-inset-right)) calc(84px + env(safe-area-inset-bottom)) max(16px, env(safe-area-inset-left));
}
main { max-width: 640px; margin: 0 auto; }
a { color: var(--accent); text-decoration: none; }
h1 { font-size: 28px; line-height: 1.2; margin: 8px 0 6px; letter-spacing: -0.01em; overflow-wrap: anywhere; }
h2 { font-size: 13px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 26px 4px 8px; }
p { margin: 8px 0; }
.muted { color: var(--muted); }
.small { font-size: 14px; }
.topbar {
  display: flex; align-items: center; justify-content: space-between; gap: 8px;
  padding-top: calc(env(safe-area-inset-top) + 8px);
  min-height: calc(env(safe-area-inset-top) + 52px);
  max-width: 640px; margin: 0 auto;
}
.topbar .title { font-size: 34px; font-weight: 700; letter-spacing: -0.02em; }
.topbar .date { color: var(--muted); font-size: 15px; }
.topbar-actions { display: flex; align-items: center; gap: 8px; }
.iconlink { display: inline-flex; align-items: center; justify-content: center; min-width: var(--tap); min-height: var(--tap); color: var(--accent); }
button.iconlink { background: transparent; padding: 0 6px; font-weight: 400; border-radius: 8px; }
button.iconlink.small { font-size: 14px; }
.back { display: inline-flex; align-items: center; min-height: var(--tap); gap: 2px; font-size: 17px; }
.card { background: var(--card); border-radius: var(--radius); overflow: hidden; }
.pad { padding: 14px 16px; }
ul.list { list-style: none; margin: 0; padding: 0; background: var(--card); border-radius: var(--radius); overflow: hidden; }
ul.list > li { display: flex; align-items: center; min-height: 56px; border-top: 0.5px solid var(--line); }
ul.list > li:first-child { border-top: 0; }
.row-main { flex: 1; min-width: 0; display: block; padding: 10px 16px 10px 0; color: var(--text); min-height: var(--tap); }
.row-main.solo { padding-left: 16px; }
.row-title { display: block; overflow-wrap: anywhere; }
.row-why { display: block; font-size: 14px; color: var(--muted); margin-top: 1px; }
.chev { color: var(--muted); padding-right: 12px; font-size: 20px; }
li.done .row-title { text-decoration: line-through; color: var(--muted); }
li.urgent .row-why { color: var(--urgent); font-weight: 500; }
ul.list > li.has-menu, ul.list > li.has-question { position: relative; flex-wrap: wrap; }
li.has-menu .row-main { padding-right: 48px; }
.row-question { flex: 1 0 100%; padding: 0 16px 12px 56px; }
.row-question.solo { padding-left: 16px; }
.row-q-prompt { font-size: 14px; color: var(--text); margin-bottom: 8px; }
.row-q-options { display: flex; flex-wrap: wrap; gap: 6px; margin: 0; }
.row-q-options button { font-size: 14px; font-weight: 500; min-height: 36px; padding: 6px 12px; border-radius: 10px; }
.row-q-options button.rec { background: var(--accent); color: var(--on-accent); }
.question-card { border: 1.5px solid var(--accent); margin: 12px 0; }
.question-head { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; flex-wrap: wrap; margin-bottom: 6px; }
.question-prompt { font-size: 18px; font-weight: 600; line-height: 1.3; margin: 4px 0 12px; }
.question-options { display: grid; gap: 8px; margin: 0; }
.question-options button { width: 100%; flex-direction: column; align-items: flex-start; text-align: left; padding: 12px 14px; gap: 2px; background: var(--bg); color: var(--text); border: 1px solid var(--line); }
.question-options button.rec { background: var(--accent-soft); border-color: var(--accent); color: var(--text); }
.question-options .opt-row { display: flex; align-items: center; gap: 8px; width: 100%; font-weight: 600; }
.question-options .opt-desc { font-size: 14px; font-weight: 400; color: var(--muted); }
details.question-other { margin-top: 10px; }
details.question-other > summary { list-style: none; min-height: 36px; display: inline-flex; align-items: center; color: var(--accent); font-size: 14px; font-weight: 500; cursor: pointer; }
details.question-other > summary::-webkit-details-marker { display: none; }
details.rowmenu { flex: 1 0 100%; }
details.rowmenu > summary { position: absolute; top: 0; right: 0; width: 48px; height: 56px; list-style: none; cursor: pointer;
  display: flex; align-items: center; justify-content: center; color: var(--muted); }
details.rowmenu > summary::-webkit-details-marker { display: none; }
details.rowmenu > summary::before { content: "⋯"; font-size: 22px; line-height: 1; }
details.rowmenu[open] > summary { color: var(--accent); }
.rowmenu .menu { display: grid; gap: 8px; padding: 0 12px 12px; }
.rowmenu form { margin: 0; }
.rowmenu button { font-size: 15px; font-weight: 500; }
.menu-verbs { display: flex; flex-wrap: wrap; gap: 8px; }
.menu-verbs > form { flex: 1 1 auto; }
.menu-verbs button { width: 100%; }
.menu-area { display: flex; gap: 8px; }
.menu-area input { flex: 1; min-width: 0; }
.tickform { margin: 0; }
.tick {
  width: 56px; height: 56px; border: 0; background: none; padding: 0; cursor: pointer;
  display: flex; align-items: center; justify-content: center; color: var(--muted);
}
.tick::before {
  content: ""; width: 24px; height: 24px; border-radius: 50%; border: 2px solid currentColor; display: block;
}
.tick:active::before { background: var(--accent-soft); }
li.done .tick { color: var(--accent); }
li.done .tick::before { background: var(--accent); border-color: var(--accent);
  background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'%3E%3Cpath d='M6 12.5l4 4 8-9' fill='none' stroke='white' stroke-width='2.6' stroke-linecap='round' stroke-linejoin='round'/%3E%3C/svg%3E");
  background-size: 100%; }
.strip { background: var(--urgent-soft); border-radius: var(--radius); margin-top: 12px; overflow: hidden; }
.strip h2 { color: var(--urgent); margin: 12px 16px 2px; }
.strip ul.list { background: transparent; }
.banner { background: var(--accent-soft); border-radius: var(--radius); padding: 12px 16px; margin-top: 12px; }
.flash { border-radius: var(--radius); padding: 12px 16px; margin: 12px 0 0; background: var(--accent-soft); }
.flash.error { background: rgba(192, 53, 43, 0.12); color: var(--danger); }
.capture { display: flex; gap: 8px; margin-top: 4px; }
.capture input { flex: 1; }
input[type=text], input[type=search], input[type=date], input[type=time], input[type=number], select, textarea {
  font: inherit; font-size: 17px; color: var(--text); background: var(--card);
  border: 1px solid var(--line); border-radius: 12px; padding: 10px 12px; min-height: var(--tap); width: 100%;
  -webkit-appearance: none; appearance: none;
}
select { background-image: linear-gradient(45deg, transparent 50%, var(--muted) 50%), linear-gradient(135deg, var(--muted) 50%, transparent 50%);
  background-position: calc(100% - 18px) 55%, calc(100% - 13px) 55%; background-size: 5px 5px; background-repeat: no-repeat; padding-right: 32px; }
textarea { min-height: 96px; resize: vertical; line-height: 1.4; }
input:focus, textarea:focus, select:focus { outline: 2px solid var(--accent); outline-offset: -1px; }
label.field { display: block; margin: 10px 0; }
/* The free-text agent name only matters once "Another agent…" is picked. */
form:has(select[name="to"]) label.other-agent { display: none; }
form:has(select[name="to"] option[value="agent"]:checked) label.other-agent { display: block; }
label.field > span { display: block; font-size: 14px; color: var(--muted); margin: 0 4px 4px; }
.check { display: flex; align-items: center; gap: 10px; min-height: var(--tap); }
.check input { width: 22px; height: 22px; accent-color: var(--accent); }
button, .btn {
  font: inherit; font-size: 17px; font-weight: 600; border: 0; border-radius: 12px; min-height: var(--tap);
  padding: 10px 16px; background: var(--accent-soft); color: var(--accent); cursor: pointer;
  display: inline-flex; align-items: center; justify-content: center; gap: 6px; text-align: center;
}
button.primary, .btn.primary { background: var(--accent); color: var(--on-accent); }
button.primary svg, .btn.primary svg { width: 19px; height: 19px; flex: none; }
button.quiet, .btn.quiet { background: transparent; font-weight: 500; }
button.danger { color: var(--danger); background: rgba(192, 53, 43, 0.1); }
button.wide, .btn.wide { width: 100%; }
button:disabled { opacity: 0.5; }
.busy button { opacity: 0.6; }
.actions { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 12px; }
.actions > * { flex: 1 1 auto; }
.inline { display: inline; margin: 0; }
fieldset.plain { border: 0; margin: 0; padding: 0; }
[hidden] { display: none !important; }
.center { text-align: center; }
.hidden-areas { list-style: none; padding: 0; margin: 12px 0; }
.hidden-areas li { margin: 4px 0; }
.empty { text-align: center; padding: 40px 16px 24px; color: var(--muted); }
.empty .big { font-size: 22px; color: var(--text); font-weight: 600; margin-bottom: 6px; }
.calm { text-align: center; padding: 28px 16px; }
.calm .big { font-size: 22px; font-weight: 600; }
.badge { display: inline-block; font-size: 12px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em;
  padding: 2px 7px; border-radius: 6px; background: var(--line); color: var(--muted); vertical-align: 2px; }
.badge.done { background: var(--accent-soft); color: var(--accent); }
.badge.expired { background: rgba(192, 53, 43, 0.12); color: var(--danger); }
.badge.waiting, .badge.urgent { background: var(--urgent-soft); color: var(--urgent); }
.badge.agent { background: var(--agent-soft); color: var(--agent); text-transform: none; letter-spacing: 0; }
.badge.private { background: var(--agent-soft); color: var(--agent); }
.badge.area { text-transform: none; letter-spacing: 0; font-weight: 500; }
a.badge.area { color: var(--accent); }
.chips { display: flex; gap: 8px; overflow-x: auto; margin: 10px 0 2px; padding-bottom: 2px; scrollbar-width: none; }
.chips-bar { display: flex; align-items: center; gap: 8px; margin: 10px 0 2px; padding-bottom: 2px; }
.chips-scroll { display: flex; gap: 8px; overflow-x: auto; flex: 1; min-width: 0; scrollbar-width: none; }
.chips a, .chips-scroll a, .chip-more > summary {
  flex: none; display: inline-flex; align-items: center; gap: 5px; min-height: 36px; padding: 0 14px; border-radius: 18px;
  background: var(--card); color: var(--text); text-decoration: none; font-size: 15px;
}
.chips a[aria-current=true], .chips-scroll a[aria-current=true],
.chips-scroll a[aria-pressed=true], .chip-more > summary[data-active=true] {
  background: var(--accent); color: var(--on-accent);
}
.chips-scroll a[aria-pressed=false] { color: var(--muted); }
.chips-scroll a.chip-reset { background: transparent; color: var(--accent); padding: 0 10px; font-weight: 500; }
.chip-more { flex: none; position: relative; }
.chip-more > summary { list-style: none; cursor: pointer; user-select: none; }
.chip-more > summary::-webkit-details-marker { display: none; }
.chip-more > summary::after { content: "▾"; font-size: 12px; opacity: 0.75; }
.chip-menu {
  position: absolute; right: 0; top: calc(100% + 6px); min-width: 190px; max-width: min(260px, calc(100vw - 32px));
  background: var(--card); border: 0.5px solid var(--line); border-radius: 12px; padding: 4px 0;
  box-shadow: 0 8px 24px rgba(0, 0, 0, 0.16); z-index: 30;
}
.chip-menu a {
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  min-height: 40px; padding: 6px 14px; color: var(--text); text-decoration: none; font-size: 15px;
}
.chip-menu a:hover, .chip-menu a:active { background: var(--seg-track); }
.chip-menu a[aria-pressed=true], .chip-menu a[aria-current=true] { color: var(--accent); font-weight: 600; }
.chip-menu .chip-check { font-size: 14px; color: var(--accent); min-width: 16px; text-align: right; }
.chip-menu .chip-sep { height: 0.5px; background: var(--line); margin: 4px 0; }
.chip-menu a.chip-manage { color: var(--muted); font-size: 14px; }
.area-setting { display: grid; gap: 10px; padding: 14px 16px; }
.area-setting + .area-setting { border-top: 0.5px solid var(--line); }
.area-setting-head { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; }
.area-setting-row { display: grid; gap: 4px; }
.area-setting-row > span { font-size: 13px; color: var(--muted); }
.next { font-size: 17px; }
.status { color: var(--muted); font-size: 15px; }
.status.urgent { color: var(--urgent); font-weight: 600; }
.md { overflow-wrap: anywhere; line-height: 1.5; }
.md > :first-child { margin-top: 0; }
.md > :last-child { margin-bottom: 0; }
.md p, .md ul, .md ol, .md blockquote, .md table, .md details, .md pre { margin: 10px 0; }
.md ul, .md ol { padding-left: 22px; }
.md li + li { margin-top: 4px; }
.md h1, .md h2, .md h3, .md h4, .md h5, .md h6 { font-size: 16px; font-weight: 600; line-height: 1.3; margin: 14px 0 6px; text-transform: none; letter-spacing: normal; color: var(--text); }
.md hr { border: 0; border-top: 0.5px solid var(--line); margin: 12px 0; }
.md blockquote { border-left: 3px solid var(--line); padding-left: 12px; color: var(--muted); }
.md :not(pre) > code { background: var(--bg); padding: 1px 5px; border-radius: 4px; font-size: 0.88em; }
.md table { border-collapse: collapse; font-size: 14px; display: block; overflow-x: auto; }
.md th, .md td { border: 0.5px solid var(--line); padding: 4px 8px; text-align: left; }
.md details { border: 0.5px solid var(--line); border-radius: 10px; padding: 0 10px; }
.md details[open] { padding-bottom: 6px; }
.md summary { padding: 8px 0; cursor: pointer; color: var(--accent); font-weight: 500; }
.md li:has(> input[type=checkbox]) { list-style: none; margin-left: -18px; }
.md li > input[type=checkbox] { margin: 0 4px 0 0; vertical-align: middle; }
details.sheet { background: var(--card); border-radius: var(--radius); margin-top: 8px; }
details.sheet > summary { list-style: none; min-height: var(--tap); display: flex; align-items: center; justify-content: space-between;
  padding: 10px 16px; font-weight: 600; color: var(--accent); cursor: pointer; }
details.sheet > summary::-webkit-details-marker { display: none; }
details.sheet > summary::after { content: "›"; color: var(--muted); font-size: 22px; transition: transform 0.15s; }
details.sheet[open] > summary::after { transform: rotate(90deg); }
details.sheet > .body { padding: 0 16px 14px; }
.verbs { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; margin-top: 10px; }
.verbs > details, .verbs > form { margin: 0; }
.verbs > details[open] { grid-column: 1 / -1; }
.verbs > form > button, .verbs > details > summary { width: 100%; }
.verbs > form:not(.priority) > button, .verbs > details:not([open]) > summary { height: 100%; }
.verbs details.sheet { margin: 0; }
.verbs details.sheet > summary { justify-content: center; background: var(--card); border-radius: var(--radius); font-weight: 500; color: var(--text); }
.verbs details.sheet > summary::after { content: none; }
.verbs details[open] > summary { color: var(--accent); font-weight: 600; }
.verbs > form > button { background: var(--card); color: var(--text); font-weight: 500; border-radius: var(--radius); }
.finish-block { margin-top: 14px; }
.finish-block > .actions { margin-top: 0; }
.action-section { margin-top: 20px; }
.action-head-row { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; margin: 0 4px 8px; }
.action-heading { font-size: 13px; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 0 4px 8px; }
.action-head-row .action-heading { margin: 0; }
.action-note { font-size: 13px; color: var(--muted); }
.action-group { background: var(--card); border-radius: var(--radius); overflow: hidden; }
.action-group.compact { margin-top: 8px; }
.action-group > * + * { border-top: 0.5px solid var(--line); }
.action-pad { padding: 12px 14px; }
.action-row { margin: 0; }
details.action-row > summary, button.action-btn {
  list-style: none; display: flex; align-items: center; justify-content: flex-start; gap: 12px;
  width: 100%; min-height: 54px; padding: 10px 14px; background: transparent; color: var(--text);
  text-align: left; font-weight: 500; border-radius: 0; cursor: pointer;
}
details.action-row > summary::-webkit-details-marker { display: none; }
details.action-row > summary::after { content: "›"; color: var(--muted); font-size: 22px; line-height: 1; margin-left: auto; transition: transform 0.15s; }
details.action-row[open] > summary::after { transform: rotate(90deg); color: var(--accent); }
details.action-row[open] > summary .act-title:not(.danger) { color: var(--accent); }
details.action-row > .body { padding: 2px 14px 14px; }
button.action-btn:active { background: var(--seg-track); }
.act-ico { flex: none; width: 32px; height: 32px; border-radius: 9px; display: inline-flex; align-items: center; justify-content: center; }
.act-ico svg { width: 18px; height: 18px; }
.act-ico.accent { background: var(--accent-soft); color: var(--accent); }
.act-ico.blue { background: var(--blue-soft); color: var(--blue); }
.act-ico.warm { background: var(--urgent-soft); color: var(--urgent); }
.act-ico.indigo { background: var(--indigo-soft); color: var(--indigo); }
.act-ico.muted { background: var(--muted-soft); color: var(--muted); }
.act-ico.danger { background: var(--danger-soft); color: var(--danger); }
.act-text { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px; }
.act-title { font-size: 16px; font-weight: 500; line-height: 1.25; color: var(--text); }
.act-title.danger { color: var(--danger); }
.act-sub { font-size: 13px; font-weight: 400; line-height: 1.3; color: var(--muted); }
.note-sheet { margin-top: 20px; }
.presets { display: flex; flex-wrap: wrap; gap: 8px; }
form.priority { display: grid; gap: 4px; }
form.priority > span { margin: 0 4px; }
.verbs > form.priority { grid-column: 1 / -1; margin: 2px 0 4px; }
.seg { display: flex; padding: 2px; gap: 2px; border-radius: 10px; background: var(--seg-track); }
.seg > button, .rowmenu .seg > button { flex: 1 1 0; min-height: 36px; padding: 4px 8px; border-radius: 8px; background: transparent;
  color: var(--text); font-size: 15px; font-weight: 500; gap: 5px; }
.seg > button > b { font-weight: 600; }
.seg > button > span { color: var(--muted); font-size: 13px; }
.seg > button[aria-pressed="true"] { background: var(--seg-thumb); box-shadow: 0 1px 3px rgba(0, 0, 0, 0.12), 0 0 0 0.5px rgba(0, 0, 0, 0.04); }
.seg > button[aria-pressed="true"] > span { color: inherit; opacity: 0.7; }
.seg > button[data-p="P0"][aria-pressed="true"] > b { color: var(--urgent); }
.presets button { flex: 1 1 40%; }
.history { list-style: none; margin: 0; padding: 0; }
.history li { padding: 10px 16px; border-top: 0.5px solid var(--line); }
.history li:first-child { border-top: 0; }
.history .when { font-size: 13px; color: var(--muted); }
.history li.agent { border-left: 3px solid var(--agent); }
.history li.sys .body { color: var(--muted); font-size: 15px; }
.feed .task { display: block; font-weight: 600; color: var(--text); text-decoration: none; }
.feed .body { display: -webkit-box; -webkit-line-clamp: 4; -webkit-box-orient: vertical; overflow: hidden; }
pre, code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 13px; }
pre { white-space: pre-wrap; overflow-wrap: anywhere; background: var(--bg); padding: 10px; border-radius: 10px; margin: 6px 0; }
table.kv { width: 100%; border-collapse: collapse; font-size: 14px; }
table.kv td { border-top: 0.5px solid var(--line); padding: 6px 4px; vertical-align: top; overflow-wrap: anywhere; }
table.kv td:first-child { color: var(--muted); width: 38%; }
.checks { list-style: none; padding: 0; margin: 6px 0; font-size: 14px; }
.checks li::before { content: "✓ "; color: var(--accent); }
.checks li.fail::before { content: "✗ "; color: var(--danger); }
.token { display: block; padding: 12px; background: var(--bg); border-radius: 10px; word-break: break-all; font-size: 14px; user-select: all; -webkit-user-select: all; }
.moment-kind { font-size: 12px; color: var(--muted); }
.linkrow { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-top: 12px; flex-wrap: wrap; }
nav.tabbar {
  position: fixed; left: 0; right: 0; bottom: 0; z-index: 10;
  display: flex; justify-content: space-around;
  background: var(--tabbar); -webkit-backdrop-filter: saturate(180%) blur(20px); backdrop-filter: saturate(180%) blur(20px);
  border-top: 0.5px solid var(--line);
  padding: 4px max(8px, env(safe-area-inset-right)) env(safe-area-inset-bottom) max(8px, env(safe-area-inset-left));
}
nav.tabbar a { flex: 1; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 2px;
  min-height: 50px; font-size: 11px; font-weight: 500; color: var(--muted); }
nav.tabbar a[aria-current=page] { color: var(--accent); }
nav.tabbar svg { width: 26px; height: 26px; }
`;

// Progressive enhancement: submit POST forms with fetch and swap the page in place, so ticking
// an item doesn't jump the scroll position. Everything still works as plain form posts.
// Submissions are queued, never dropped: quick successive captures must all arrive. Text typed
// while a request is in flight survives the swap.
const JS = `
let chain = Promise.resolve();
let held = false;
function formData(f, submitter) {
  const body = new URLSearchParams();
  for (const el of f.elements) {
    if (!el.name || el.disabled) continue;
    if (el.type === "submit" || el.tagName === "BUTTON") continue;
    if ((el.type === "checkbox" || el.type === "radio") && !el.checked) continue;
    body.append(el.name, el.value);
  }
  if (submitter && submitter.name) body.append(submitter.name, submitter.value);
  return body;
}
function fieldKey(el) {
  const f = el.form;
  return (f ? (f.getAttribute("action") || "") : "") + "|" + (el.id || el.name);
}
const TEXT = "input[type=text], input:not([type]), input[type=search], textarea";
// Carry over anything the person has typed and not yet sent: fields changed from what the page
// loaded with, except values that were just submitted (the server's answer replaces those).
// Sheets other than the one that was submitted keep their open/closed state, so one opened
// while the request was in flight isn't snapped shut.
function swap(doc, submitted, form) {
  const typed = new Map();
  let focused = null;
  for (const el of document.querySelectorAll(TEXT)) {
    const k = fieldKey(el);
    if (el.value !== el.defaultValue && submitted.get(k) !== el.value) typed.set(k, el.value);
    if (el === document.activeElement) focused = k;
  }
  const oldSheets = keyed(document, "details", sheetKey);
  for (const [k, d] of keyed(doc, "details", sheetKey)) {
    const old = oldSheets.get(k);
    if (old && !old.contains(form)) d.open = old.open;
  }
  document.title = doc.title;
  document.body.replaceWith(doc.body);
  for (const el of document.querySelectorAll(TEXT)) {
    const k = fieldKey(el);
    if (typed.has(k)) {
      el.value = typed.get(k);
      const d = el.closest("details");
      if (d) d.open = true;
    }
    if (k === focused) el.focus();
  }
}
document.addEventListener("submit", (e) => {
  const f = e.target;
  if (!(f instanceof HTMLFormElement) || f.method.toLowerCase() !== "post" || "hard" in f.dataset) return;
  e.preventDefault();
  const body = formData(f, e.submitter);
  const s = e.submitter;
  const action = (s && s.getAttribute("formaction")) || f.getAttribute("action") || location.pathname;
  if ("capture" in f.dataset) {
    const input = f.querySelector("input[name=title]");
    if (input) input.value = "";
  }
  const submitted = new Map();
  for (const el of f.querySelectorAll(TEXT)) submitted.set(fieldKey(el), el.value);
  chain = chain.then(async () => {
    try {
      const res = await fetch(action, { method: "POST", body, credentials: "same-origin" });
      const doc = new DOMParser().parseFromString(await res.text(), "text/html");
      // Ignore the fragment: a page reached by "show more" carries one, the redirect never does.
      const moved = res.redirected && res.url !== location.href.split("#")[0];
      if (moved) history.pushState(null, "", res.url);
      swap(doc, submitted, f);
      shownAt = Date.now();
      if (moved) window.scrollTo(0, 0);
      // A post answered with a page rather than a redirect (a conflict, a refusal) shows
      // something that exists only in this response; a live refresh must not replace it.
      held = !res.redirected;
    } catch {
      const fallback = document.createElement("form");
      fallback.method = "post";
      fallback.action = action;
      for (const [k, v] of body) {
        const i = document.createElement("input");
        i.type = "hidden"; i.name = k; i.value = v;
        fallback.appendChild(i);
      }
      document.body.appendChild(fallback);
      fallback.submit();
    }
  });
});
window.addEventListener("popstate", () => location.reload());

// Live updates: the server says when something this person can see has changed, and the page
// re-fetches itself and swaps in quietly. Whatever the person is in the middle of stays as it
// is: an open sheet keeps its own fields (including the revision it was opened at, so a
// concurrent edit still shows as a conflict), typed text and focus survive, and so does the
// scroll position and any message or welcome-back summary on screen.
let liveQueued = false;
// Time alone changes some pages (a new day's list at 4am, "enough for now" running out) with
// no event to announce it, so a page this old is refreshed while shown, or when shown again.
const STALE_MS = 10 * 60 * 1000;
let shownAt = Date.now();
let livePending = false;
let source = null;
function sheetKey(d) {
  const s = d.querySelector("summary");
  const f = d.querySelector("form");
  return (s ? s.textContent.trim() : "") + "|" + (f ? f.getAttribute("action") || "" : "");
}
function keyed(root, sel, keyOf) {
  const out = new Map();
  for (const el of root.querySelectorAll(sel)) {
    const base = keyOf(el);
    let i = 0;
    while (out.has(base + "#" + i)) i++;
    out.set(base + "#" + i, el);
  }
  return out;
}
function liveSwap(doc) {
  // Fields are keyed by form, name and position, so same-named fields in forms that share an
  // action (several open token dialogs, say) keep their own values.
  const typed = new Map();
  let focusKey = null;
  const active = document.activeElement;
  for (const [k, el] of keyed(document, TEXT, fieldKey)) {
    if (el.value !== el.defaultValue) typed.set(k, el.value);
    if (el === active) focusKey = k;
  }
  const sel = focusKey ? [active.selectionStart, active.selectionEnd] : null;
  const kept = [];
  const oldSheets = keyed(document, "details", sheetKey);
  for (const [k, d] of keyed(doc, "details", sheetKey)) {
    const old = oldSheets.get(k);
    if (!old || !doc.body.contains(d)) continue;
    if (old.open) {
      d.replaceWith(old);
      kept.push(old);
    } else d.open = false;
  }
  const shown = document.querySelector("main > .flash");
  const main = doc.querySelector("main");
  if (shown && main && !main.querySelector(".flash")) main.prepend(shown);
  // The welcome-back summary is shown once per return; a live refresh mustn't swallow it.
  const away = document.querySelector("[data-away]");
  if (away && main && !doc.querySelector("[data-away]")) {
    const capture = main.querySelector("form[data-capture]");
    if (capture) capture.after(away);
    else main.prepend(away);
  }
  const y = window.scrollY;
  document.title = doc.title;
  document.body.replaceWith(doc.body);
  for (const [k, el] of keyed(document, TEXT, fieldKey)) {
    // A kept sheet is the same element as before, values and all.
    const same = kept.some((d) => d.contains(el));
    if (!same && typed.has(k)) el.value = typed.get(k);
    if (same ? el === active : k === focusKey) {
      el.focus({ preventScroll: true });
      if (sel && el.setSelectionRange) try { el.setSelectionRange(sel[0], sel[1]); } catch {}
    }
  }
  window.scrollTo(0, y);
  pushInit();
}
// Skip changes this page already shows: usually this tab's own action, whose response has
// just been swapped in. Refreshing again would only move things under the person's finger.
let liveWanted = [];
function alreadyShown(d) {
  const b = document.body;
  if (Number(b.getAttribute("data-live")) < d.cursor) return false;
  return d.at === undefined || Number(b.getAttribute("data-live-at")) > d.at;
}
function liveRefresh(e) {
  if (e) { try { liveWanted.push(JSON.parse(e.data)); } catch {} }
  if (document.hidden) { livePending = true; return; }
  if (liveQueued) return;
  liveQueued = true;
  chain = chain.then(async () => {
    liveQueued = false;
    const wanted = liveWanted;
    liveWanted = [];
    if (held || !document.body.hasAttribute("data-live")) return;
    if (wanted.length && wanted.every(alreadyShown)) return;
    try {
      const url = location.href;
      const res = await fetch(url, { credentials: "same-origin" });
      if (res.redirected || (res.status !== 200 && res.status !== 404)) return;
      const doc = new DOMParser().parseFromString(await res.text(), "text/html");
      if (held || location.href !== url || !doc.body.hasAttribute("data-live")) return;
      liveSwap(doc);
      shownAt = Date.now();
    } catch {}
  });
}
function liveConnect() {
  const at = document.body && document.body.getAttribute("data-live");
  if (at === null || !window.EventSource) return;
  if (source && source.readyState !== EventSource.CLOSED) return;
  const rendered = document.body.getAttribute("data-live-at") || "";
  source = new EventSource("/live?after=" + encodeURIComponent(at) + "&at=" + encodeURIComponent(rendered));
  source.addEventListener("change", liveRefresh);
}
document.addEventListener("DOMContentLoaded", liveConnect);
setInterval(() => {
  if (!document.hidden && Date.now() - shownAt > STALE_MS) liveRefresh();
}, 60 * 1000);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) return;
  liveConnect();
  if (livePending || Date.now() - shownAt > STALE_MS) { livePending = false; liveRefresh(); }
});
async function copyText(text) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {}
  }
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.position = "fixed";
  ta.style.top = "-9999px";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  let ok = false;
  try { ok = document.execCommand("copy"); } catch {}
  ta.remove();
  return ok;
}
document.addEventListener("click", (e) => {
  const b = e.target.closest && e.target.closest("[data-copy]");
  if (!b) return;
  const el = document.getElementById(b.dataset.copy);
  if (!el) return;
  copyText(el.textContent.trim()).then((ok) => {
    if (!ok) return;
    if (!b.dataset.copyLabel) b.dataset.copyLabel = b.textContent;
    b.textContent = "Copied";
    if ("copyReset" in b.dataset) {
      clearTimeout(b._copyTimer);
      b._copyTimer = setTimeout(() => { b.textContent = b.dataset.copyLabel; }, 2000);
    }
  });
});

// Web Push on the notifications page. Subscribing has to start inside the tap (Safari asks
// for permission only then). The page lists this person's registered browsers, so a browser
// removed from the list reads as off even though it still holds a subscription.
function b64Bytes(s) {
  const raw = atob((s + "=".repeat((4 - (s.length % 4)) % 4)).replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(raw, (ch) => ch.charCodeAt(0));
}
function pushLabel() {
  const ua = navigator.userAgent;
  const dev = /iPhone/.test(ua) ? "iPhone" : /iPad/.test(ua) ? "iPad" : /Android/.test(ua) ? "Android" : /Mac/.test(ua) ? "Mac" : /Windows/.test(ua) ? "Windows" : "Computer";
  const br = /Edg[/]/.test(ua) ? "Edge" : /Firefox[/]/.test(ua) ? "Firefox" : /Chrome[/]/.test(ua) ? "Chrome" : /Safari[/]/.test(ua) ? "Safari" : "browser";
  const home = window.matchMedia && matchMedia("(display-mode: standalone)").matches ? " (Home Screen)" : "";
  return dev + " · " + br + home;
}
function pushSupported() {
  return "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
}
async function pushSub() {
  const reg = await navigator.serviceWorker.getRegistration("/");
  return reg ? reg.pushManager.getSubscription() : null;
}
async function pushInit() {
  const box = document.querySelector("[data-push]");
  if (!box) return;
  const status = box.querySelector("[data-push-status]");
  const on = box.querySelector("[data-push-on]");
  const off = box.querySelector("[data-push-off]");
  const show = (text, canOn, canOff) => { status.textContent = text; on.hidden = !canOn; off.hidden = !canOff; };
  if (!pushSupported()) {
    return show(/iPhone|iPad/.test(navigator.userAgent)
      ? "To get notifications in the browser, add Tuit to your Home Screen (Share, then Add to Home Screen) and open it from there. The Tuit iPhone app can also notify you."
      : "This browser can't show notifications.", false, false);
  }
  if (Notification.permission === "denied") return show("Notifications are blocked for Tuit in this browser's settings.", false, false);
  const sub = await pushSub().catch(() => null);
  const known = JSON.parse(box.dataset.endpoints || "[]");
  if (sub && known.includes(sub.endpoint)) show("On for this device.", false, true);
  else show("Off for this device.", true, false);
}
async function pushPost(path, body) {
  const res = await fetch(path, {
    method: "POST", credentials: "same-origin",
    headers: { "content-type": "application/json" }, body: JSON.stringify(body),
  });
  if (!res.ok) {
    let msg = "The server didn't accept it.";
    try { msg = (await res.json()).message || msg; } catch {}
    throw new Error(msg);
  }
}
document.addEventListener("click", async (e) => {
  const b = e.target.closest && e.target.closest("[data-push-on], [data-push-off]");
  if (!b) return;
  const box = b.closest("[data-push]");
  const status = box.querySelector("[data-push-status]");
  b.disabled = true;
  try {
    if (b.hasAttribute("data-push-on")) {
      const perm = await Notification.requestPermission();
      if (perm !== "granted") throw new Error("Notifications weren't allowed.");
      const reg = await navigator.serviceWorker.register("/sw.js", { scope: "/" });
      await navigator.serviceWorker.ready;
      const old = await reg.pushManager.getSubscription();
      if (old) await old.unsubscribe();
      const sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: b64Bytes(box.dataset.key) });
      const json = sub.toJSON();
      await pushPost("/settings/notifications/devices", { endpoint: json.endpoint, keys: json.keys, label: pushLabel() });
    } else {
      const sub = await pushSub();
      if (sub) {
        await pushPost("/settings/notifications/devices/unsubscribe", { endpoint: sub.endpoint });
        await sub.unsubscribe();
      }
    }
    location.reload();
  } catch (err) {
    status.textContent = String((err && err.message) || err);
    b.disabled = false;
  }
});
document.addEventListener("DOMContentLoaded", () => { pushInit(); });
document.addEventListener("click", (e) => {
  for (const d of document.querySelectorAll("details.chip-more[open]")) {
    if (!d.contains(e.target)) d.open = false;
  }
});
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape") return;
  for (const d of document.querySelectorAll("details.chip-more[open]")) d.open = false;
});

// Google Drive picker on the task page, when configured. Google's scripts load only once
// someone opens the sheet holding the button, and the Drive token lives in this page's memory.
// Listeners are on the document because a swap replaces the body.
let driveToken = null;
let driveLoading = null;
function loadScript(src) {
  return new Promise((resolve, reject) => {
    const s = document.createElement("script");
    s.src = src; s.async = true; s.onload = resolve; s.onerror = reject;
    document.head.appendChild(s);
  });
}
function driveLoad() {
  if (!driveLoading) {
    driveLoading = Promise.all([
      loadScript("https://accounts.google.com/gsi/client"),
      loadScript("https://apis.google.com/js/api.js").then(() => new Promise((r) => gapi.load("picker", r))),
    ]).catch((err) => { driveLoading = null; throw err; });
  }
  return driveLoading;
}
function driveStatus(b, text) {
  const s = b.parentElement.querySelector("[data-drive-status]");
  if (s) s.textContent = text;
}
document.addEventListener("toggle", (e) => {
  const d = e.target;
  if (d instanceof HTMLDetailsElement && d.open && d.querySelector("[data-drive-pick]")) driveLoad().catch(() => {});
}, true);
document.addEventListener("click", (e) => {
  const b = e.target.closest && e.target.closest("[data-drive-pick]");
  if (!b) return;
  if (!(window.google && google.accounts && google.picker)) {
    driveStatus(b, "Connecting to Google Drive…");
    driveLoad().then(
      () => driveStatus(b, "Ready: tap the button again."),
      () => driveStatus(b, "Couldn't reach Google Drive. Paste a link instead."),
    );
    return;
  }
  if (driveToken && driveToken.expires > Date.now()) { drivePick(b); return; }
  // Asked for inside the tap, so the browser lets Google's sign-in window open.
  google.accounts.oauth2.initTokenClient({
    client_id: b.dataset.clientId,
    scope: "https://www.googleapis.com/auth/drive.file",
    callback: (r) => {
      if (r.error) { driveStatus(b, "Google sign-in didn't finish."); return; }
      driveToken = { value: r.access_token, expires: Date.now() + (Number(r.expires_in) - 60) * 1000 };
      drivePick(b);
    },
    error_callback: () => driveStatus(b, "Google sign-in didn't finish."),
  }).requestAccessToken();
});
function drivePick(b) {
  const form = b.parentElement.querySelector("form[data-drive-form]");
  const upload = new google.picker.DocsUploadView();
  if (b.dataset.folder) upload.setParent(b.dataset.folder);
  new google.picker.PickerBuilder()
    .addView(new google.picker.DocsView(google.picker.ViewId.DOCS).setIncludeFolders(true).setSelectFolderEnabled(true))
    .addView(upload)
    .enableFeature(google.picker.Feature.MULTISELECT_ENABLED)
    .setOAuthToken(driveToken.value)
    .setDeveloperKey(b.dataset.apiKey)
    .setAppId(b.dataset.appId)
    .setOrigin(location.origin)
    .setCallback((data) => {
      if (data.action !== google.picker.Action.PICKED || !form) return;
      form.elements.namedItem("items").value = JSON.stringify(
        data.docs.map((d) => ({ url: d.url, title: d.name, mime_type: d.mimeType })),
      );
      form.requestSubmit();
    })
    .build()
    .setVisible(true);
}
`;

const ICONS = {
  now: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M8 12.5l2.8 2.8L16.5 9"/></svg>`,
  ),
  tasks: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.5" y="4.5" width="3" height="3" rx="0.8"/><path d="M10 6h10.5"/><rect x="3.5" y="10.5" width="3" height="3" rx="0.8"/><path d="M10 12h10.5"/><rect x="3.5" y="16.5" width="3" height="3" rx="0.8"/><path d="M10 18h10.5"/></svg>`,
  ),
  queues: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 6h16M4 12h16M4 18h10"/></svg>`,
  ),
  feed: raw(
    `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 12h4l3-7 4 14 3-7h4"/></svg>`,
  ),
  settings: raw(
    `<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="8" r="4"/><path d="M4.5 20c1.4-3.6 4.3-5.5 7.5-5.5s6.1 1.9 7.5 5.5"/></svg>`,
  ),
  back: raw(
    `<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 5l-7 7 7 7"/></svg>`,
  ),
};

export function settingsLink(): Html {
  return html`<a class="iconlink" href="/settings" aria-label="Settings">${ICONS.settings}</a>`;
}

export function backLink(href: string, label: string): Html {
  return html`<a class="back" href="${href}">${ICONS.back}${label}</a>`;
}

function tabbar(tab: Tab): Html {
  const t = (id: Exclude<Tab, null>, href: string, label: string) =>
    html`<a href="${href}" ${tab === id ? raw('aria-current="page"') : ""}>${ICONS[id]}<span>${label}</span></a>`;
  return html`<nav class="tabbar" aria-label="Main">
    ${t("now", "/", "Now")}${t("tasks", "/tasks", "Tasks")}${t("queues", "/queues", "Queues")}${t("feed", "/feed", "Feed")}
  </nav>`;
}

export function flashBox(flash: Flash | null): Html {
  if (!flash) return html``;
  return html`<div class="flash ${flash.kind}" role="${flash.kind === "error" ? "alert" : "status"}">${flash.text}</div>`;
}

export function page(opts: {
  title: string;
  tab: Tab;
  top: Html;
  body: Html;
  flash?: Flash | null;
  /** For a signed-in page: where it was rendered. Turns on live updates. */
  live?: LiveMark;
}): Html {
  return html`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="Tuit">
<meta name="theme-color" content="#f2f2f7" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#000000" media="(prefers-color-scheme: dark)">
<meta name="format-detection" content="telephone=no">
<link rel="manifest" href="/manifest.webmanifest">
<link rel="icon" href="/static/icon.svg" type="image/svg+xml">
<link rel="apple-touch-icon" href="/static/apple-touch-icon.png">
<title>${opts.title}</title>
<style>${raw(CSS)}</style>
<script>${raw(JS)}</script>
</head>
<body${opts.live ? html` data-live="${opts.live.cursor}" data-live-at="${opts.live.at}"` : ""}>
<header class="topbar">${opts.top}</header>
<main>
${flashBox(opts.flash ?? null)}
${opts.body}
</main>
${opts.tab !== null ? tabbar(opts.tab) : ""}
</body>
</html>`;
}

export const MANIFEST = {
  name: "Tuit",
  short_name: "Tuit",
  start_url: "/",
  scope: "/",
  display: "standalone",
  background_color: "#f2f2f7",
  theme_color: "#1f7a68",
  icons: [
    { src: "/static/icon-192.png", sizes: "192x192", type: "image/png" },
    { src: "/static/icon-512.png", sizes: "512x512", type: "image/png" },
    { src: "/static/icon.svg", sizes: "any", type: "image/svg+xml" },
  ],
};
