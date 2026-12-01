// ScrollSection: a menu section with its own scroll viewport and scrollbar.
//
// MenuScroll (core/menuscroll.js) clamps the *whole* dropdown to the work
// area, which keeps rows on screen but leaves one long list sharing that
// budget with every other feature's rows: with 15 clipboard entries the
// history eats the popup and the sections below it are pushed out of sight,
// and a single scrollbar gives no hint that the history itself is long.
//
// This module owns exactly one thing: turn a PopupMenuSection into a section
// whose own rows live in a viewport, clamped to whatever room is left after
// the *other* menu rows, and show a real scrollbar when they overflow. It
// builds no rows and knows no feature — a feature calls addMenuItem() as it
// always did and calls syncHeight() after changing the row set.
//
// Shell behaviour this relies on (checked against shell-src/):
// - PopupMenuSection is a plain JS class over PopupMenuBase; its `actor` is
//   only what gets added to the parent's box, so pointing it at a ScrollView
//   keeps every signal/active-changed path intact (popupMenu.js:1386).
// - St.ScrollView reports min_height = 0 only when the vertical policy is not
//   NEVER, and its natural height is the child's, so `max-height` on the
//   viewport is what the parent box sees.
// - St.ScrollView scrolls itself on wheel events but does not follow keyboard
//   focus; the focused row is scrolled in by the `active-changed` listener
//   below (same approach as menuscroll.js).

import GLib from 'gi://GLib';
import St from 'gi://St';

import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

import {chromeHeight} from './menuscroll.js';

// Rows the viewport keeps visible when the rest of the menu leaves it less
// room than that. Only a last resort: as long as there is room, the section
// takes whatever the other rows do not need, which is what keeps the outer
// viewport from ever overflowing (and scrolling) on its own.
const MIN_VISIBLE_ROWS = 4;

// Fallback row height when the section is still empty and nothing can be
// measured (`.popup-menu-item` padding + label is ~38px).
const FALLBACK_ROW_HEIGHT = 38;

export class ScrollSection extends PopupMenu.PopupMenuSection {
    /**
     * @param {object} [options]
     * @param {object} [options.menu] owning PopupMenu; when given, the section
     *   re-clamps and rewinds on every open
     * @param {object} [options.host] shell-side contract, usually
     *   `indicator.menuHost`:
     *   `contentBudget()` logical px the whole menu content may occupy,
     *   `onLayoutChanged(callback)` subscribe to work-area changes
     * @param {number} [options.minRows] rows kept visible at minimum
     */
    constructor({menu = null, host = null, minRows = MIN_VISIBLE_ROWS} = {}) {
        super();

        this._menu = menu;
        this._host = host;
        this._minRows = minRows;
        this._openId = 0;
        this._activeId = 0;
        this._unsubscribeLayout = null;
        this._destroyed = false;

        const scroll = new St.ScrollView({
            style_class: 'gtb-section-scroll',
            hscrollbar_policy: St.PolicyType.NEVER,
            // Flipped to AUTOMATIC by syncHeight() only while the rows
            // overflow: an always-on policy reserves the scrollbar's width
            // even when the history is two entries long.
            vscrollbar_policy: St.PolicyType.NEVER,
            // Not an overlay: the point of this viewport is a scrollbar the
            // user can actually see and drag, not a fade-in indicator.
            overlay_scrollbars: false,
            clip_to_allocation: true,
            reactive: true,
            x_expand: true,
            // Not y_expand: the menu box hands leftover height to expanding
            // children, and when the dropdown already overflows that leftover
            // is negative, which collapses the viewport to a pixel. The
            // max-height from syncHeight() is what sizes it.
            y_expand: false,
        });
        // `super()` painted the section class on the bare box; the box keeps it
        // (rows are still laid out as a section), the viewport gets its own.
        this.box.add_style_class_name('gtb-section-body');
        scroll.set_child(this.box);

        // Replace the section's actor (super() pointed it at the bare box):
        // the parent menu now adds the viewport to its box, and the section
        // still owns the rows inside it.
        scroll._delegate = this;
        this.actor = scroll;
        this._scroll = scroll;

        this._activeId = this.connect('active-changed', (_section, item) =>
            this._scrollToItem(item));

        if (menu) {
            this._openId = menu.connect('open-state-changed', (_menu, open) => {
                if (!open)
                    return;
                this.syncHeight();
                this.resetScroll();
            });
        }

        this._unsubscribeLayout = host?.onLayoutChanged?.(
            () => this.syncHeight()) ?? null;
    }

    get scrollView() {
        return this._scroll;
    }

    destroy() {
        // PopupMenuBase wires `destroy` of its actor to this.destroy(), and
        // super.destroy() destroys that actor — so this method re-enters. The
        // flag keeps the teardown single-shot instead of destroying an already
        // disposed viewport.
        if (this._destroyed)
            return;
        this._destroyed = true;

        if (this._openId) {
            this._menu?.disconnect(this._openId);
            this._openId = 0;
        }
        if (this._activeId) {
            this.disconnect(this._activeId);
            this._activeId = 0;
        }
        if (this._unsubscribeLayout) {
            this._unsubscribeLayout();
            this._unsubscribeLayout = null;
        }
        this._menu = null;
        this._host = null;
        this._scroll = null;
        super.destroy();
    }

    /**
     * Recompute the clamp and the scrollbar policy. Cheap and idempotent:
     * called on open, on layout change, and by the owner after it swaps rows.
     */
    syncHeight() {
        const scroll = this._scroll;
        if (!scroll || this._destroyed)
            return;
        // While the dropdown is closed the clamp is meaningless, and touching
        // the style would queue a relayout that can outlive the popup (the
        // BoxPointer is torn down at disable, and a late allocation on it is a
        // JS error). The open-state handler resyncs it anyway.
        if (this._menu && !this._menu.isOpen)
            return;

        const budget = this._host?.contentBudget?.() ?? 0;
        if (!(budget > 0)) {
            // No shell budget (headless tests, or the indicator is gone):
            // leave the viewport unclamped and let the outer viewport cope.
            scroll.style = '';
            scroll.vscrollbar_policy = St.PolicyType.NEVER;
            return;
        }

        // `max-height` clamps the viewport's content box and the theme then
        // adds padding/border on top (see menuscroll.js), so the chrome comes
        // out of the budget here as well.
        const chrome = chromeHeight(scroll);
        const room = Math.max(0, Math.floor(budget) - chrome);
        const others = this._otherRowsHeight();
        const [, natural] = this.box.get_preferred_height(-1);
        const leftover = Math.max(0, room - others);

        // The section owns the *only* flexible height in the dropdown, so the
        // clamp has to do two things at once: take every pixel the other rows
        // leave unused (so the outer viewport never has anything to scroll),
        // and never take more than the rows actually need (a three-entry
        // history must not leave a screen-high hole under the list).
        //
        // `others + available` therefore never exceeds `room`, which is the
        // one property the outer viewport needs to stay still. Only when the
        // other rows alone eat the whole budget (leftover == 0) is there no
        // room to divide, and the section keeps a few rows of its own so it
        // stays reachable at all — the outer viewport scrolls in that case,
        // and that is the last resort rather than the normal path.
        const floor = Math.min(this._floorHeight(), natural);
        let available;
        if (natural <= leftover)
            available = natural;
        else if (leftover > 0)
            available = leftover;
        else
            available = floor;

        // `min-height` as well: the menu box can be allocated less height than
        // its rows need, and St's box layout then shrinks children toward their
        // minimum — a viewport whose minimum is 0 collapses to nothing and the
        // rows disappear. Pinning both bounds keeps the clamp intact.
        let height = Math.floor(available);
        scroll.style = `min-height: ${height}px; max-height: ${height}px;`;

        // `_otherRowsHeight()` can only add up what the rows ask for, and a row
        // padded by the theme, a separator's margin or a label that wraps to a
        // second line each leave a few pixels behind. Those pixels are exactly
        // what makes the outer viewport scroll by a few px — the whole dropdown
        // shifting instead of the list moving. So after the layout ran, the
        // overflow is read back from the outer adjustment (the ground truth) and
        // taken off this viewport.
        this._correctOverflow(height);

        // The scrollbar itself is the affordance; it only earns its width
        // while the rows really overflow the clamp.
        const overflowing = natural > height + 1;
        scroll.vscrollbar_policy = overflowing
            ? St.PolicyType.AUTOMATIC
            : St.PolicyType.NEVER;
        if (overflowing)
            scroll.add_style_pseudo_class('scrolled');
        else
            scroll.remove_style_pseudo_class('scrolled');
    }

    // Shrink by whatever the outer viewport reports as scrollable. The style
    // above is applied on the next layout, so the read-back is deferred one
    // idle turn; two rounds cover a correction that itself changes the total.
    _correctOverflow(height) {
        this._pendingHeight = height;
        if (this._overflowId)
            return;
        this._overflowId = GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
            this._overflowId = 0;
            const scroll = this._scroll;
            if (!scroll || this._destroyed)
                return GLib.SOURCE_REMOVE;

            const outer = this._outerAdjustment();
            if (!outer)
                return GLib.SOURCE_REMOVE;

            const over = Math.ceil(outer.get_upper() - outer.get_page_size());
            if (over <= 1)
                return GLib.SOURCE_REMOVE;

            const next = Math.max(0, (this._pendingHeight ?? 0) - over);
            this._pendingHeight = next;
            scroll.style = `min-height: ${next}px; max-height: ${next}px;`;
            this._correctOverflow(next);
            return GLib.SOURCE_REMOVE;
        });
    }

    // The viewport that scrolls the whole menu (MenuScroll wraps the menu box),
    // or null when the section is not inside one.
    _outerAdjustment() {
        for (let actor = this._scroll?.get_parent(); actor; actor = actor.get_parent()) {
            if (actor instanceof St.ScrollView)
                return actor.vadjustment;
        }
        return null;
    }

    /** Rewind to the newest rows (the list is newest-first). */
    resetScroll() {
        this._scroll?.vadjustment?.set_value(0);
    }

    // --- internals ---------------------------------------------------------

    // Height the *other* menu rows need, so the section only takes the rest.
    // Natural heights: rows that have not been allocated yet still report one.
    _otherRowsHeight() {
        const box = this._menu?.box;
        if (!box || !this._scroll)
            return 0;

        let total = 0;
        for (const child of box.get_children()) {
            if (child === this._scroll || !child.visible)
                continue;
            const [, natural] = child.get_preferred_height(-1);
            total += natural;
        }
        return total;
    }

    // Minimum the viewport may shrink to: a few real rows when one can be
    // measured, a fixed row estimate while the section is empty.
    _floorHeight() {
        const rows = this.box.get_children().filter(child => child.visible);
        let rowHeight = FALLBACK_ROW_HEIGHT;
        if (rows.length) {
            const [, natural] = rows[0].get_preferred_height(-1);
            if (natural > 0)
                rowHeight = natural;
        }
        return rowHeight * Math.max(1, this._minRows);
    }

    _scrollToItem(item) {
        const actor = item?.actor;
        const scroll = this._scroll;
        if (!scroll || !actor)
            return;
        try {
            ensureVisible(scroll, actor);
        } catch (e) {
            // A row outside this section (a nested submenu's) is not an error.
        }
    }
}

// Scroll `actor` into `scroll` without shell's animationUtils import, which
// would pull a shell module into this otherwise shell-agnostic file. Same
// arithmetic: walk to the viewport, then clamp the adjustment.
function ensureVisible(scroll, actor) {
    const adjustment = scroll.vadjustment;
    let [value, , upper, , , pageSize] = adjustment.get_values();

    let y1 = 0;
    let y2 = 0;
    let parent = actor;
    while (parent && parent !== scroll) {
        const box = parent.get_allocation_box();
        y1 += box.y1;
        y2 += box.y2;
        parent = parent.get_parent();
    }
    if (parent !== scroll)
        throw new Error('actor not in scroll view');

    // allocation_box y2 is already relative to the actor's own top; only the
    // ancestor offsets accumulate.
    y2 = y1 + actor.get_allocation_box().get_height();

    if (y1 < value)
        adjustment.set_value(Math.max(0, y1));
    else if (y2 > value + pageSize)
        adjustment.set_value(Math.min(upper, y2 - pageSize));
}
