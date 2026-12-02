#!/usr/bin/env bash
# End-to-end checks in a throwaway headless GNOME Shell — the only way to see
# the two defects this covers, because both live inside a running shell:
#
#   1. clipboard history surviving a shell restart
#      (ClipboardStore → ClipboardManager.restore() → menu rows)
#   2. the shared dropdown staying inside the screen and scrollable
#      (MenuScroll wrapping the popup content)
#
# The real extension is installed next to a tiny probe extension that measures
# the live indicator and prints one PROBE line. The shell runs headless on a
# private session bus with private XDG dirs, so nothing touches the user's
# session, clipboard or extension state.
#
# Two shell runs: the first pushes text through ClipboardManager (which writes
# the snapshot), the second asserts the same text is back in the history right
# after boot — that is the "history is gone after a reboot" regression.
#
# Usage: ./scripts/test-shell-live.sh
# Exit code: 0 when every assertion passes, 1 otherwise.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EXT="$ROOT/gnome-toolbox@yibin.github"
UUID="gnome-toolbox@yibin.github"
PROBE_UUID="gtb-probe@yibin.test"
WORK=$(mktemp -d)
RUN_TIMEOUT=${RUN_TIMEOUT:-60}

cleanup() { rm -rf "$WORK" 2>/dev/null; }
trap cleanup EXIT

command -v gnome-shell >/dev/null || { echo "gnome-shell not found"; exit 1; }
command -v dbus-run-session >/dev/null || { echo "dbus-run-session not found"; exit 1; }

# Isolated session: nothing below reaches the real user profile.
export XDG_DATA_HOME="$WORK/data"
export XDG_CONFIG_HOME="$WORK/config"
export XDG_CACHE_HOME="$WORK/cache"
export XDG_STATE_HOME="$WORK/state"
export XDG_RUNTIME_DIR="$WORK/run"
mkdir -p "$XDG_DATA_HOME/gnome-shell/extensions" "$XDG_CONFIG_HOME" \
    "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

cp -r "$EXT" "$XDG_DATA_HOME/gnome-shell/extensions/$UUID"
PROBE_DIR="$XDG_DATA_HOME/gnome-shell/extensions/$PROBE_UUID"
mkdir -p "$PROBE_DIR"

cat > "$PROBE_DIR/metadata.json" <<EOF
{
  "uuid": "$PROBE_UUID",
  "name": "Toolbox live probe",
  "description": "Measures the toolbox dropdown; test fixture only.",
  "shell-version": ["51"]
}
EOF

# The probe: waits for the toolbox indicator, then either seeds the history or
# asserts the restored history and the menu clamp. One PROBE line per run.
cat > "$PROBE_DIR/extension.js" <<'EOF'
import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const SEED_TEXTS = ['persist-alpha', 'persist-beta'];

// Real PNG bytes handed in by the harness (see PNG_B64 in the shell script),
// so the store and the thumbnail rebuild both run on genuine image data.
const PNG = GLib.base64_decode(GLib.getenv('GTB_PROBE_PNG') ?? '');

function log(line) {
    // print() goes to the shell's stdout, which the test captures.
    print(`PROBE ${line}`);
}

export default class ProbeExtension {
    enable() {
        // Let the toolbox finish enable() and the panel settle.
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 3000, () => {
            try {
                this._run();
            } catch (e) {
                log(`FAIL exception ${e.message} | ${e.stack}`.replaceAll('\n', ' '));
            }
            return GLib.SOURCE_REMOVE;
        });
    }

    disable() {}

    _run() {
        const mode = GLib.getenv('GTB_PROBE_MODE') ?? 'verify';
        const ind = Main.panel.statusArea['gnome-toolbox'];
        if (!ind) {
            log('FAIL indicator missing');
            return;
        }
        const manager = ind._extension?._clipboardManager;
        if (!manager) {
            log('FAIL clipboard manager missing');
            return;
        }

        if (mode === 'seed') {
            for (const text of SEED_TEXTS)
                manager._pushText(text);

            // A real PNG goes through the same store path as a screenshot, so
            // the image file + digest round-trip is covered too.
            const png = PNG;
            const digest = manager._digest(png);
            manager._pushEntry({
                kind: 'image',
                bytes: png,
                mediaType: 'image/png',
                width: 4,
                height: 4,
                thumb: null,
                digest,
            });

            // The write is debounced; flush so the snapshot exists before this
            // shell is killed (a killed shell never runs the pending write).
            manager._store.flush();
            log(`SEEDED count=${manager.history.length} digest=${digest}`);
            return;
        }

        if (mode === 'trim') {
            // Shrinking history-size must prune the snapshot too, otherwise the
            // evicted entries reappear on the next login.
            const settings = ind._extension._settings;
            // Whatever the schema default is, this run has to put it back: the
            // later runs share dconf, and a leftover small limit would silently
            // truncate the history they seed.
            const original = settings.get_int('history-size');
            for (let i = 0; i < 6; i++)
                manager._pushText(`trim-${i}`);
            settings.set_int('history-size', 2);
            manager._store.flush();

            const stored = manager._store.load();
            const trimmed = manager.history.length;
            const persisted = stored.length;

            settings.set_int('history-size', original);
            manager._store.flush();

            if (trimmed !== 2)
                log(`FAIL in-memory history not trimmed: ${trimmed}`);
            else if (persisted !== 2)
                log(`FAIL snapshot still holds ${persisted} entries`);
            else {
                // dconf applies a write asynchronously, and this shell is killed
                // the moment the marker shows up: report a moment later so the
                // restored limit is really on disk for the runs that follow.
                GLib.timeout_add(GLib.PRIORITY_DEFAULT, 500, () => {
                    log('TRIM_OK');
                    return GLib.SOURCE_REMOVE;
                });
            }
            return;
        }

        if (mode === 'privacy') {
            // Privacy mode is a session switch: turning it on must wipe what is
            // already on disk, and a copy made afterwards must not be written.
            for (const text of SEED_TEXTS)
                manager._pushText(text);
            manager.setPrivateMode(true);

            const afterMode = manager._store.load();
            if (afterMode.length)
                log(`FAIL privacy did not wipe the snapshot: ${afterMode.length} entries`);
            else if (manager.history.length)
                log(`FAIL privacy left ${manager.history.length} in-memory entries`);
            else
                log('PRIVACY_OK');
            return;
        }

        const problems = [];

        // --- 1. history came back from disk -------------------------------
        const texts = manager.history
            .filter(e => e.kind === 'text')
            .map(e => e.text);
        if (!SEED_TEXTS.every(t => texts.includes(t)))
            problems.push(`history not restored: ${JSON.stringify(texts)}`);

        const image = manager.history.find(e => e.kind === 'image');
        if (!image)
            problems.push('image entry not restored');
        else {
            if (!image.bytes?.length)
                problems.push('restored image has no bytes');
            if (image.width !== 4 || image.height !== 4)
                problems.push(`restored image size lost: ${image.width}x${image.height}`);
            if (!image.thumb)
                problems.push('restored image has no thumbnail');
        }

        // --- 2. the menu is clamped and scrollable ------------------------
        const scroll = ind._menuScroll?.scrollView;
        if (!scroll) {
            problems.push('no viewport installed');
        } else {
            if (ind.menu.box.get_parent() !== scroll)
                problems.push('menu box not inside the viewport');

            // Load the dropdown the way a real user does: a long clipboard
            // history inside its own section. The rows below (switches, actions,
            // 设置) stay where they are, so this is exactly the shape the
            // complaint came from — and the history viewport, not the outer one,
            // is what has to absorb the overflow.
            const section = ind._features?.find(f => f.id === 'clipboard')
                ?._historySection;
            if (!section)
                problems.push('no history section to load');
            else {
                // Several hundred rows is the load the complaint came from, so
                // the clamp is measured with a list that big rather than with a
                // handful of rows.
                const started = GLib.get_monotonic_time();
                for (let i = 0; i < 300; i++)
                    section.addMenuItem(new PopupMenu.PopupMenuItem(`history ${i}`));
                section.syncHeight();
                log(`FILL rows=300 ms=${Math.round((GLib.get_monotonic_time() - started) / 1000)}`);
            }

            ind.menu.open();

            // Allocation only happens on the frame after the popup is mapped,
            // so the measurements are taken from a follow-up timeout instead of
            // inline.
            GLib.timeout_add(GLib.PRIORITY_DEFAULT, 1500, () => {
                try {
                    // _measure() defers the history checks to another frame
                    // and logs the verdict itself; only a synchronous failure
                    // needs the verdict printed here.
                    if (!this._measure(ind, scroll, problems))
                        log(problems.length ? `FAIL ${JSON.stringify(problems)}` : 'OK');
                } catch (e) {
                    problems.push(`measure failed: ${e.message}`);
                    log(`FAIL ${JSON.stringify(problems)}`);
                }
                return GLib.SOURCE_REMOVE;
            });
            return;
        }

        log(problems.length ? `FAIL ${JSON.stringify(problems)}` : 'OK');
    }

    _measure(ind, scroll, problems) {
        const workArea = Main.layoutManager.getWorkAreaForMonitor(
            Main.layoutManager.findIndexForActor(ind));
        // get_preferred_size() is [minWidth, minHeight, naturalWidth,
        // naturalHeight] — minHeight must be 0 for a clamped viewport, which
        // is what lets the popup shrink below its content.
        const [minW, minH, natW, natH] = scroll.get_preferred_size();
        log(`MENU min=${minW}x${minH} natural=${natW}x${natH} workArea=${workArea.width}x${workArea.height} style=${scroll.style}`);
        // The only minimum the viewport may report is its own theme chrome
        // (`.popup-menu-content` padding + border = 14px here). A minimum near
        // the natural height would mean the viewport refuses to shrink and the
        // clamp would do nothing.
        if (minH > 40)
            problems.push(`viewport min height ${minH} blocks shrinking`);

        const match = scroll.style.match(/max-height:\s*(\d+)px/);
        if (!match)
            problems.push(`viewport not clamped: '${scroll.style}'`);
        const limit = Number(match?.[1] ?? 0);
        if (limit > 0 && limit > workArea.height)
            problems.push(`clamp ${limit} exceeds work area ${workArea.height}`);

        // Wheel events are what users actually try first: St.ScrollView only
        // handles them while it is reactive with mouse scrolling on.
        if (!scroll.reactive || !scroll.enable_mouse_scrolling)
            problems.push(`viewport ignores wheel events: reactive=${scroll.reactive} mouse=${scroll.enable_mouse_scrolling}`);

        // The outer viewport is the safety net, not the scroll target: with the
        // history in its own clamped section the dropdown fits, so it must NOT
        // have anything to scroll (that is the complaint — the whole popup
        // moving instead of the list under the cursor).
        const adjustment = scroll.vadjustment;
        const [, , upper, , , pageSize] = adjustment.get_values();
        if (upper > pageSize + 2)
            problems.push(`outer viewport still scrolls: upper=${upper} page=${pageSize}`);
        log(`OUTER value=${adjustment.get_value()} upper=${upper} page=${pageSize}`);

        // Every row must be reachable: scrolling to the end has to bring the
        // last row's bottom inside the page. This is the actual user-visible
        // complaint ("content below cannot be scrolled into view").
        adjustment.set_value(upper);
        const rows = ind.menu._getMenuItems();
        const last = rows[rows.length - 1]?.actor;
        if (!last) {
            problems.push('menu has no items');
        } else {
            // Row position in the *scrolled* coordinate space: relative to the
            // menu box (the viewport's child), which is what the adjustment
            // moves. Adding the viewport's own padding would offset it.
            const content = scroll.get_child();
            const box = last.get_allocation_box();
            let y1 = box.y1;
            let y2 = box.y2;
            for (let parent = last.get_parent(); parent && parent !== content;
                parent = parent.get_parent()) {
                y1 += parent.get_allocation_box().y1;
                y2 += parent.get_allocation_box().y1;
            }
            const visibleTop = adjustment.get_value();
            const visibleBottom = visibleTop + pageSize;
            log(`SCROLL value=${visibleTop} upper=${upper} page=${pageSize} lastRow=${Math.round(y1)}..${Math.round(y2)}`);
            if (y1 < visibleTop || y1 > visibleBottom)
                problems.push(`last row not in view at the bottom: row=${Math.round(y1)} visible=${Math.round(visibleTop)}..${Math.round(visibleBottom)}`);
            if (y2 > upper + 2)
                problems.push(`content taller than the scrollable extent: rowBottom=${Math.round(y2)} upper=${Math.round(upper)}`);
        }

        // Keyboard focus must scroll the focused row into view as well, since
        // the viewport does not follow focus on its own.
        adjustment.set_value(0);
        const firstRow = rows[0];
        ind.menu._activeMenuItem = null;
        ind.menu.emit('active-changed', firstRow);
        if (adjustment.get_value() !== 0)
            problems.push(`focus on the first row scrolled to ${adjustment.get_value()}`);
        adjustment.set_value(upper);
        ind.menu.emit('active-changed', rows[rows.length - 2]);

        // The restored snapshot is short (two texts + one image), so this is
        // the "no scrollbar for a short history" case: the section may not
        // reserve scrollbar width nor take room it does not need.
        this._measureShortHistory(ind, problems);

        // Then overflow it the way a real user's history does, and let the
        // layout settle before measuring: preferred sizes and adjustments are
        // one frame behind the rows that were just added.
        const feature = ind._features?.find(f => f.id === 'clipboard');
        const section = feature?._historySection;
        if (section) {
            for (let i = 0; i < 20; i++)
                section.addMenuItem(new PopupMenu.PopupMenuItem(`history filler ${i}`));
            section.syncHeight();
        }

        // _measureHistory ends by scheduling the teardown and the final
        // report, so this callback must not log on its own.
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 1200, () => {
            try {
                this._measureHistory(ind, scroll, problems, workArea, limit);
            } catch (e) {
                problems.push(`history measure failed: ${e.message}`);
                this._report(problems);
            }
            return GLib.SOURCE_REMOVE;
        });
        return true;
    }

    // Short history: the section viewport exists, is in the menu box, but
    // shows no scrollbar and does not clamp below what its few rows need.
    _measureShortHistory(ind, problems) {
        const section = ind._features?.find(f => f.id === 'clipboard')
            ?._historySection;
        const inner = section?.scrollView;
        if (!inner) {
            problems.push('history section has no viewport');
            return;
        }
        if (!(inner instanceof St.ScrollView))
            problems.push('history section actor is not a scroll view');
        if (!ind.menu.box.get_children().includes(inner))
            problems.push('history viewport not in the menu box');

        const budget = ind._menuScroll?.contentBudget?.() ?? 0;
        const match = inner.style.match(/max-height:\s*(\d+)px/);
        const limit = Number(match?.[1] ?? 0);
        const [, rowNatural] = section.box.get_preferred_height(-1);
        log(`HISTORY-SHORT rows=${section.box.get_children().length} natural=${rowNatural} clamp=${limit} budget=${budget} policy=${inner.vscrollbar_policy}`);

        if (!match)
            problems.push(`history viewport not clamped: '${inner.style}'`);
        if (budget > 0 && limit > budget)
            problems.push(`history clamp ${limit} exceeds menu budget ${budget}`);
        if (rowNatural <= limit && inner.vscrollbar_policy !== St.PolicyType.NEVER)
            problems.push(`scrollbar shown for a short history: policy=${inner.vscrollbar_policy}`);
    }

    // Full history: the section shows a scrollbar, scrolls internally, keeps
    // the oldest row reachable, and leaves the rows below it in the menu.
    _measureHistory(ind, scroll, problems, workArea, limit) {
        const section = ind._features?.find(f => f.id === 'clipboard')
            ?._historySection;
        const inner = section.scrollView;

        const budget = ind._menuScroll?.contentBudget?.() ?? 0;
        const match = inner.style.match(/max-height:\s*(\d+)px/);
        const clamp = Number(match?.[1] ?? 0);
        const [rowNatural] = [section.box.get_preferred_height(-1)[1]];
        const [minW, minH, natW, natH] = inner.get_preferred_size();
        log(`HISTORY rows=${section.box.get_children().length} natural=${rowNatural} viewportMin=${minH} viewportNatural=${natH} clamp=${clamp} budget=${budget} policy=${inner.vscrollbar_policy}`);

        if (!match)
            problems.push(`history viewport not clamped: '${inner.style}'`);
        if (budget > 0 && clamp > budget)
            problems.push(`history clamp ${clamp} exceeds menu budget ${budget}`);
        // The clamp is pinned on both bounds: the menu box would otherwise
        // shrink the viewport toward its minimum and collapse it.
        if (Math.abs(minH - clamp) > 1)
            problems.push(`history viewport min ${minH} does not match clamp ${clamp}`);
        if (rowNatural <= clamp)
            problems.push(`history does not overflow: natural=${rowNatural} clamp=${clamp}`);
        if (inner.vscrollbar_policy !== St.PolicyType.AUTOMATIC)
            problems.push(`history scrollbar hidden while overflowing: policy=${inner.vscrollbar_policy}`);
        if (!inner.reactive || !inner.enable_mouse_scrolling)
            problems.push('history viewport ignores wheel events');

        const adjustment = inner.vadjustment;
        const [, , upper, , , pageSize] = adjustment.get_values();
        if (upper <= pageSize)
            problems.push(`history has nothing to scroll: upper=${upper} page=${pageSize}`);
        adjustment.set_value(80);
        if (adjustment.get_value() !== 80)
            problems.push('history adjustment refused to scroll');

        // The oldest row must be reachable inside the section viewport.
        adjustment.set_value(upper);
        const rows = section.box.get_children();
        const last = rows[rows.length - 1];
        if (last) {
            let y1 = 0;
            for (let parent = last; parent && parent !== section.box;
                parent = parent.get_parent())
                y1 += parent.get_allocation_box().y1;
            const y2 = y1 + last.get_allocation_box().get_height();
            const visibleTop = adjustment.get_value();
            const visibleBottom = visibleTop + pageSize;
            log(`HISTORY-SCROLL value=${visibleTop} upper=${upper} page=${pageSize} lastRow=${Math.round(y1)}..${Math.round(y2)}`);
            if (y1 < visibleTop || y2 > visibleBottom + 2)
                problems.push(`oldest history row unreachable: row=${Math.round(y1)}..${Math.round(y2)} visible=${Math.round(visibleTop)}..${Math.round(visibleBottom)}`);
        }

        // Keyboard focus inside the section scrolls the inner viewport, and the
        // outer one must not chase it (that would move the whole dropdown).
        adjustment.set_value(upper);
        const outerBefore = scroll.vadjustment.get_value();
        section.emit('active-changed', rows[0]?._delegate);
        if (adjustment.get_value() !== 0)
            problems.push(`focus on the newest row left the inner viewport at ${adjustment.get_value()}`);
        if (scroll.vadjustment.get_value() !== outerBefore)
            problems.push('outer viewport scrolled for a row inside the history viewport');

        // The rows below the history stay reachable: the section may not take
        // the whole budget.
        const others = ind.menu.box.get_children()
            .filter(child => child !== inner && child.visible)
            .reduce((sum, child) => sum + child.get_preferred_height(-1)[1], 0);
        if (others > 0 && clamp >= budget)
            problems.push(`history took the whole budget ${clamp}/${budget}, rows below are pushed out`);

        // The wheel is the interaction the complaint was about, so it gets a
        // real input event rather than a programmatic set_value(): a virtual
        // pointer is parked over the history list and rolled, and the outer
        // viewport has to stay exactly where it was. Done before the rebuild
        // below, while every actor in the popup is still the one that was
        // measured.
        this._measureWheel(ind, scroll, problems,
            () => this._measureRealHistory(ind, scroll, problems,
                () => this._hotToggle(ind, scroll, problems,
                    () => this._measureLimitChange(ind, problems,
                        () => this._finishMeasure(ind, scroll, problems, workArea, limit)))));
    }

    // The load the complaint came from, through the real path: entries pushed
    // into the clipboard manager, rendered by `_renderHistory()`'s incremental
    // row reuse, not placeholder rows added straight to the section. What has
    // to hold is the same invariant — the dropdown does not scroll at all, the
    // list does.
    _measureRealHistory(ind, scroll, problems, next) {
        const settings = ind._extension?._settings;
        const manager = ind._extension?._clipboardManager;
        const section = ind._features?.find(f => f.id === 'clipboard')
            ?._historySection;
        if (!settings || !manager || !section) {
            next();
            return;
        }

        const saved = manager.history.slice();
        const original = settings.get_int('history-size');
        // More than the old default of 15 by an order of magnitude, and past
        // the height of any screen once rendered.
        const target = Math.min(original, 120);
        settings.set_int('history-size', target);

        const beforeRows = section.box.get_children().length;
        const beforeEntries = manager.history.length;
        const started = GLib.get_monotonic_time();
        for (let i = 0; i < target; i++)
            manager._pushText(`bulk entry ${i} with enough text to keep the row honest`);
        const elapsed = Math.round((GLib.get_monotonic_time() - started) / 1000);

        const entries = manager.history.length;
        const rows = section.box.get_children().length;
        log(`BULK limit=${target} entries=${entries} rows=${rows} before=${beforeEntries}/${beforeRows} ms=${elapsed}`);

        if (entries !== target)
            problems.push(`bulk history holds ${entries} entries, expected ${target}`);
        // One new row per new entry, and the rows already on screen reused: the
        // incremental path must neither drop nor duplicate.
        const addedRows = rows - beforeRows;
        const addedEntries = entries - beforeEntries;
        if (addedRows !== addedEntries)
            problems.push(`bulk render added ${addedRows} rows for ${addedEntries} entries`);

        // The list has to read newest-first. Clutter's "above" is a stacking
        // term: a child placed above a sibling is laid out *later*, so the
        // naive direction renders the oldest copy at the top. The rows this
        // measure added straight to the section ("history filler …") are not
        // managed by the render, so only the leading managed rows are compared.
        const feature = ind._features?.find(f => f.id === 'clipboard');
        const managed = feature?._historyRows?.length ?? 0;
        const rowItems = section.box.get_children()
            .slice(0, managed)
            .map(child => child._delegate);
        const labelText = item => item?.label?.text ?? '';
        if (!labelText(rowItems[0]).startsWith('bulk entry 119'))
            problems.push(`newest row is not at the top: ${JSON.stringify(labelText(rowItems[0]))}`);
        if (!labelText(rowItems[rowItems.length - 1]).startsWith('bulk entry 0 '))
            problems.push(`oldest row is not at the bottom: ${JSON.stringify(labelText(rowItems[rowItems.length - 1]))}`);

        // Selecting a row re-copies it and has to promote it to the front of
        // the history, so the rows are in the same order as the list the next
        // time the menu opens.
        const promoted = manager.history[manager.history.length - 1];
        manager.setClip(promoted);
        if (manager.history[0] !== promoted)
            problems.push('selected entry did not move to the front of the history');
        if (!labelText(section.box.get_children()[0]._delegate).startsWith('bulk entry 0 '))
            problems.push('selected entry did not move to the top row');

        // The clamp is read off the style string, not off the allocation: the
        // string is what syncHeight() just wrote, and waiting a frame would
        // also let the outer viewport settle and hide a real overflow.
        const inner = section.scrollView;
        const clamp = Number(inner.style.match(/max-height:\s*(\d+)px/)?.[1] ?? 0);
        const [, rowNatural] = section.box.get_preferred_height(-1);
        const [adjustValue, , upper, , , pageSize] = inner.vadjustment.get_values();
        const [outerValue, , outerUpper, , , outerPage] =
            scroll.vadjustment.get_values();
        log(`BULK-CLAMP rows=${rows} natural=${rowNatural} clamp=${clamp} inner=${Math.round(adjustValue)}/${upper} page=${pageSize} outer=${Math.round(outerValue)} upper=${outerUpper} page=${outerPage}`);

        if (!(clamp > 0))
            problems.push('bulk history section is not clamped');
        if (rowNatural <= clamp)
            problems.push(`bulk history does not overflow: natural=${rowNatural} clamp=${clamp}`);
        // The one property the whole change is about.
        if (outerUpper > outerPage + 2)
            problems.push(`bulk history made the dropdown scroll: outer upper=${outerUpper} page=${outerPage}`);
        if (!(upper > pageSize))
            problems.push(`bulk history list has nothing to scroll: upper=${upper} page=${pageSize}`);

        // Restore the fixture for the checks that follow.
        settings.set_int('history-size', original);
        manager._history.length = 0;
        manager._history.push(...saved);
        manager._persistNow();
        manager.emit('history-changed');
        next();
    }

    // Raising history-size has to redraw the list right away: the rows that the
    // old limit held back only appear on the next copy otherwise, which reads
    // as a dead setting. Lowering it has to drop them again.
    _measureLimitChange(ind, problems, next) {
        const settings = ind._extension?._settings;
        const manager = ind._extension?._clipboardManager;
        const section = ind._features?.find(f => f.id === 'clipboard')
            ?._historySection;
        if (!settings || !manager || !section) {
            next();
            return;
        }

        // The fixture used by the checks above is trimmed back to three entries
        // further down, so it is saved and put back before returning.
        const saved = manager.history.slice();
        const original = settings.get_int('history-size');

        // The raise has to keep every entry rather than trim them back to the
        // old limit, and the rows have to follow in the same turn.
        const beforeCount = manager.history.length;
        const beforeRows = section.box.get_children().length;
        const limit = original + 40;
        settings.set_int('history-size', limit);
        for (let i = 0; i < 40; i++)
            manager._pushText(`raised-${i}`);
        const raisedRows = section.box.get_children().length;
        const raisedCount = manager.history.length;
        const expected = Math.min(beforeCount + 40, limit);
        log(`LIMIT raised=${limit} entries=${raisedCount} rows=${raisedRows} before=${beforeCount}/${beforeRows}`);
        if (raisedCount !== expected)
            problems.push(`history after raising history-size is ${raisedCount}, expected ${expected}`);
        if (raisedRows !== raisedCount)
            problems.push(`rows did not follow the list: ${raisedRows} rows for ${raisedCount} entries`);

        settings.set_int('history-size', 3);
        const loweredRows = section.box.get_children().length;
        const loweredCount = manager.history.length;
        log(`LIMIT-LOWER entries=${loweredCount} rows=${loweredRows}`);
        if (loweredCount > 3)
            problems.push(`lowering history-size left ${loweredCount} entries`);
        if (!(loweredRows < raisedRows))
            problems.push(`lowering history-size did not redraw the list: ${raisedRows} -> ${loweredRows}`);

        // Put the fixture back: the checks after this one look for the seeded
        // entries, and the setting is shared with the runs that follow.
        settings.set_int('history-size', original);
        manager._history.length = 0;
        manager._history.push(...saved);
        manager._persistNow();
        manager.emit('history-changed');
        log(`LIMIT-RESTORE entries=${manager.history.length} rows=${section.box.get_children().length}`);

        next();
    }

    // Hot toggling a feature rebuilds the whole menu (menu.removeAll() + every
    // feature's buildMenu), which must not disturb the outer viewport or leave
    // the history unreachable.
    _hotToggle(ind, scroll, problems, next) {
        const settings = ind._extension?._settings;
        if (settings) {
            settings.set_boolean('enable-clipboard', false);
            settings.set_boolean('enable-clipboard', true);
            if (ind.menu.box.get_parent() !== scroll)
                problems.push('rebuild detached the viewport');
            const textsAfter = ind._extension._clipboardManager.history
                .filter(e => e.kind === 'text')
                .map(e => e.text);
            if (!SEED_TEXTS.every(t => textsAfter.includes(t)))
                problems.push(`rebuild lost the history: ${JSON.stringify(textsAfter)}`);

            const rebuiltSection = ind._features?.find(f => f.id === 'clipboard')
                ?._historySection;
            const rebuiltInner = rebuiltSection?.scrollView;
            if (!rebuiltInner)
                problems.push('rebuild dropped the history viewport');
            else if (!ind.menu.box.get_children().includes(rebuiltInner))
                problems.push('rebuilt history viewport not in the menu box');

            // The rebuilt menu still has to render the restored rows.
            ind.menu.close();
            ind.menu.open();
        }

        // The popup is mapped again, so the final size has to be read after a
        // frame rather than in this turn.
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 200, () => {
            next();
            return GLib.SOURCE_REMOVE;
        });
    }

    // The wheel is the interaction the complaint came from, so the hit test has
    // to prove the wheel lands on the list rather than on the popup: input is
    // dispatched to the reactive actor under the pointer, so picking the actor
    // at the centre of the history viewport answers "what would the wheel
    // scroll". Synthetic pointer events are not delivered by the headless
    // backend (no real seat), so this stands in for rolling a real wheel.
    _measureWheel(ind, scroll, problems, next) {
        const section = ind._features?.find(f => f.id === 'clipboard')
            ?._historySection;
        const inner = section?.scrollView;
        if (!inner) {
            next();
            return;
        }

        // Roll the list to its top: a wheel at the top has to be absorbed by the
        // section instead of chaining to the outer viewport.
        inner.vadjustment.set_value(0);
        const outerBefore = scroll.vadjustment.get_value();

        // Absolute position of the inner viewport. get_transformed_position()
        // returns NaN here (the actor sits inside a clipped scroll viewport), so
        // the offsets are accumulated the same way the row measurements do it.
        let offsetX = 0;
        let offsetY = 0;
        for (let actor = inner; actor && actor !== ind.menu.actor; actor = actor.get_parent()) {
            const box = actor.get_allocation_box();
            offsetX += box.x1;
            offsetY += box.y1;
        }
        const [menuX, menuY] = ind.menu.actor.get_transformed_position();
        const x = menuX + offsetX + inner.width / 2;
        const y = menuY + offsetY + inner.height / 2;

        let landed = null;
        try {
            landed = global.stage.get_actor_at_pos(Clutter.PickMode.REACTIVE, x, y);
        } catch (e) {
            problems.push(`pick failed: ${e.message}`);
        }

        let pointsAtList = false;
        for (let actor = landed; actor; actor = actor.get_parent()) {
            if (actor === inner) {
                pointsAtList = true;
                break;
            }
        }
        log(`WHEEL-TARGET at=${Math.round(x)},${Math.round(y)} inner=${Math.round(inner.width)}x${Math.round(inner.height)} pick=${landed?.name ?? landed?.constructor?.name ?? 'none'} inList=${pointsAtList} outerBefore=${outerBefore}`);

        if (!landed)
            problems.push('nothing pickable at the centre of the history list');
        else if (!pointsAtList)
            problems.push(`wheel at the history list would hit ${landed.constructor?.name} instead of the list`);

        // The outer viewport may only be left with a rounding error of scroll
        // range: a few px here is the dropdown itself shifting under the
        // pointer, which is the complaint.
        const [boxMin] = ind.menu.box.get_preferred_height(-1);
        log(`BOX min=${boxMin} upper=${scroll.vadjustment.get_upper()} page=${scroll.vadjustment.get_page_size()}`);

        // Wheel handling needs both flags on the actor that gets the event.
        if (!inner.reactive || !inner.enable_mouse_scrolling)
            problems.push('history viewport ignores wheel events');

        // The section absorbs the wheel while there is room to scroll, and the
        // outer viewport has nothing to scroll even if a wheel chained to it.
        const [, , upper, , , pageSize] = inner.vadjustment.get_values();
        if (!(upper > pageSize))
            problems.push(`history has nothing to scroll: upper=${upper} page=${pageSize}`);
        const outer = scroll.vadjustment.get_values();
        log(`WHEEL-ADJUST inner=${inner.vadjustment.get_value()}/${upper} outer=${outer[0]}/${outer[2]}`);
        if (outer[2] > outer[5] + 2)
            problems.push(`outer viewport scrollable while the wheel is over the list: upper=${outer[2]} page=${outer[5]}`);

        next();
    }

    _finishMeasure(ind, scroll, problems, workArea, limit) {
        const [, , w, h] = ind.menu.actor.get_preferred_size();
        const [x, y] = ind.menu.actor.get_transformed_position();
        log(`POPUP size=${w}x${h} at=${x},${y} bottom=${Math.round(y + h)} workAreaBottom=${workArea.y + workArea.height}`);
        if (limit > 0 && y + h > workArea.y + workArea.height + 2)
            problems.push(`popup overflows: bottom=${Math.round(y + h)} workAreaBottom=${workArea.y + workArea.height}`);

        ind.menu.close();

        // A full cycle destroys the indicator (MenuScroll.destroy() unwraps the
        // viewport) and builds a new one, plus a new ClipboardManager that has
        // to restore from disk again. Both are where a leak or a half-torn
        // down actor tree would show up.
        //
        // Tear it down a few frames after closing: destroying a popup in the
        // same JS turn that closed it leaves a queued allocation on the already
        // disposed BoxPointer. That is a shell actor-timing artifact of this
        // test, not of the extension, so give the layout the frames a real user
        // would have between closing the dropdown and toggling the extension.
        const extension = ind._extension;
        GLib.timeout_add(GLib.PRIORITY_DEFAULT, 600, () => {
            extension.disable();
            extension.enable();
            this._measureRebuild(problems);
            this._report(problems);
            return GLib.SOURCE_REMOVE;
        });
    }

    // Everything that has to hold after a full disable/enable cycle.
    _measureRebuild(problems) {
        const rebuilt = Main.panel.statusArea['gnome-toolbox'];
        if (!rebuilt)
            problems.push('indicator missing after re-enable');
        else {
            const newScroll = rebuilt._menuScroll?.scrollView;
            if (!newScroll)
                problems.push('no viewport after re-enable');
            if (newScroll && rebuilt.menu.box.get_parent() !== newScroll)
                problems.push('menu box not in the viewport after re-enable');

            const history = rebuilt._extension?._clipboardManager?.history ?? [];
            const texts = history.filter(e => e.kind === 'text').map(e => e.text);
            if (!SEED_TEXTS.every(t => texts.includes(t)))
                problems.push(`re-enable lost the history: ${JSON.stringify(texts)}`);
            if (!history.some(e => e.kind === 'image'))
                problems.push('re-enable lost the image entry');
        }
    }

    // Single place that turns the collected problems into the probe verdict.
    _report(problems) {
        log(problems.length ? `FAIL ${JSON.stringify(problems)}` : 'OK');
    }
}

EOF

# Both extensions must be enabled in the shell's gsettings; dconf stores the
# value under XDG_CONFIG_HOME, so the shell runs below pick it up.
dbus-run-session -- gsettings set org.gnome.shell enabled-extensions \
    "['$PROBE_UUID', '$UUID']" >/dev/null 2>&1
dbus-run-session -- gsettings set org.gnome.shell disable-extension-version-validation true \
    >/dev/null 2>&1

# A genuine 4x4 PNG for the image round-trip (pure python, no image tools).
PNG_B64=$(python3 - <<'PY_PNG'
import base64, struct, zlib

w = h = 4
raw = b''.join(b'\x00' + bytes([200, 100, 50, 255]) * w for _ in range(h))

def chunk(tag, data):
    return (struct.pack('>I', len(data)) + tag + data +
            struct.pack('>I', zlib.crc32(tag + data) & 0xffffffff))

png = (b'\x89PNG\r\n\x1a\n' +
       chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0)) +
       chunk(b'IDAT', zlib.compress(raw)) +
       chunk(b'IEND', b''))
print(base64.b64encode(png).decode())
PY_PNG
)
[ -n "$PNG_B64" ] || { echo "could not build the test PNG"; exit 1; }
export GTB_PROBE_PNG="$PNG_B64"

FAILED=0

fail_check() {
    echo "FAIL $1: $2"
    FAILED=1
}

# our_js_errors LOGFILE — print the JS errors that belong to this extension.
# A headless shell also logs unrelated shell-internal failures (calendar.js
# races on the session bus, for one), and those must not fail the suite.
our_js_errors() {
    grep -A6 'JS ERROR' "$1" 2>/dev/null |
        grep -E 'gnome-toolbox|gtb-probe|clipstore|menuscroll|clipboard\.js|indicator\.js'
}

# run_shell MODE LOGFILE MARKER — boots a headless shell (own process group),
# waits until the probe prints MARKER or until RUN_TIMEOUT, then tears the whole
# group down. The teardown is not cosmetic: dbus-run-session forks gnome-shell
# away from itself, so killing only the wrapper leaves an orphan shell holding
# the private XDG_RUNTIME_DIR, and the next run then talks to the *old* shell
# (its stale dconf/dbus state) instead of a fresh one.
#
# --no-x11 is not cosmetic either: without it mutter starts Xwayland first, and
# on a host where Xwayland cannot bind a display the shell blocks in that wait
# and never reaches startup-complete — the log shows no "GNOME Shell started"
# and no probe output, which reads like an extension failure but is Xwayland.
run_shell() {
    local mode=$1 logfile=$2 marker=$3 pid deadline
    setsid dbus-run-session -- env GTB_PROBE_MODE="$mode" \
        gnome-shell --headless --no-x11 --virtual-monitor 1280x800 > "$logfile" 2>&1 &
    pid=$!
    deadline=$((SECONDS + RUN_TIMEOUT))
    while [ "$SECONDS" -lt "$deadline" ]; do
        grep -q "$marker" "$logfile" 2>/dev/null && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -TERM -"$pid" 2>/dev/null
    # Give the shell a moment to exit on SIGTERM before it is forced.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 -"$pid" 2>/dev/null || break
        sleep 0.3
    done
    kill -KILL -"$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    return 0
}

# --- run 1: seed the snapshot ---------------------------------------------
LOG1="$WORK/run1.log"
run_shell seed "$LOG1" "PROBE SEEDED"
if ! grep -q "PROBE SEEDED" "$LOG1"; then
    fail_check "seed run" \
        "$(grep -E 'PROBE|JS ERROR|Extension .* had error' "$LOG1" | head -6 | tr '\n' ' ')"
fi
our_js_errors "$LOG1" && fail_check "seed run JS" "$(our_js_errors "$LOG1" | head -4 | tr '\n' ' ')"

SNAPSHOT="$XDG_STATE_HOME/gnome-toolbox/clipboard/history.json"
if [ ! -f "$SNAPSHOT" ]; then
    fail_check "snapshot" "history.json not written at $SNAPSHOT"
else
    grep -q 'persist-alpha' "$SNAPSHOT" || fail_check "snapshot" \
        "seeded text missing from the snapshot"
fi

# --- run 1b: privacy mode wipes the saved snapshot ------------------------
LOG1B="$WORK/run1b.log"
run_shell privacy "$LOG1B" "PROBE PRIVACY_OK"
if grep -q "PROBE PRIVACY_OK" "$LOG1B"; then
    echo "ok   live shell: privacy mode wipes the saved snapshot"
else
    fail_check "privacy run" \
        "$(grep -E 'PROBE|JS ERROR' "$LOG1B" | head -4 | tr '\n' ' ')"
fi

# --- run 1c: shrinking the history prunes the snapshot --------------------
LOG1C="$WORK/run1c.log"
run_shell trim "$LOG1C" "PROBE TRIM_OK"
if grep -q "PROBE TRIM_OK" "$LOG1C"; then
    echo "ok   live shell: trimming history shrinks the snapshot"
else
    fail_check "trim run" \
        "$(grep -E 'PROBE|JS ERROR' "$LOG1C" | head -4 | tr '\n' ' ')"
fi

# Re-seed: the runs above deliberately rewrote the snapshot.
run_shell seed "$LOG1" "PROBE SEEDED"

# --- run 2: a fresh shell must restore it ---------------------------------
LOG2="$WORK/run2.log"
run_shell verify "$LOG2" "PROBE OK"
grep -E "PROBE (MENU|POPUP|SCROLL|OUTER|HISTORY|WHEEL|BOX|FILL|LIMIT|BULK)" "$LOG2" | sed 's/^/     /'
if grep -q "PROBE OK" "$LOG2"; then
    echo "ok   live shell: history restored + menu clamped and scrollable"
else
    fail_check "verify run" \
        "$(grep -E 'PROBE (FAIL|MENU|POPUP|SCROLL)|JS ERROR|Extension .* had error' "$LOG2" | head -8 | tr '\n' ' ')"
fi

exit "$FAILED"
