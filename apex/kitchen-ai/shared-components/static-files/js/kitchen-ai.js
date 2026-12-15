/* Kitchen AI - small client helpers (no external libraries). */
window.kitchenAI = (function (apex) {
    "use strict";

    function textOf(itemName) {
        return apex.item(itemName).getValue() || "";
    }

    function notify(msg) {
        apex.message.showPageSuccess(msg);
    }

    /* Copy an item's text to the clipboard (FR-3.5 fallback on desktop). */
    function copy(itemName, doneMsg) {
        var text = textOf(itemName);
        var msg = doneMsg || "Post copied. Paste it in your WhatsApp group.";
        if (!text) { return; }
        if (navigator.clipboard && window.isSecureContext) {
            navigator.clipboard.writeText(text).then(function () { notify(msg); });
        } else {
            var ta = document.createElement("textarea");
            ta.value = text;
            document.body.appendChild(ta);
            ta.select();
            document.execCommand("copy");
            document.body.removeChild(ta);
            notify(msg);
        }
    }

    /* Open WhatsApp with the post prefilled; the owner picks the group (FR-3.5). */
    function shareWhatsApp(itemName) {
        var text = textOf(itemName);
        if (!text) { return; }
        window.open("https://wa.me/?text=" + encodeURIComponent(text), "_blank", "noopener");
    }

    /* Native share sheet on phones (WhatsApp, Telegram, SMS...), else copy. */
    function shareNative(itemName) {
        var text = textOf(itemName);
        if (!text) { return; }
        if (navigator.share) {
            navigator.share({ text: text }).catch(function () { /* user cancelled */ });
        } else {
            copy(itemName);
        }
    }

    /* ------------------------------------------------------------ New order
       Dish picker: +/- steppers write [{"dm":id,"qty":n}] into a hidden item
       and keep the sticky cart bar in sync. The server re-prices everything. */
    var rupee = "₹";

    function fmt(n) {
        return rupee + (Math.round(n * 100) / 100).toLocaleString("en-IN", { maximumFractionDigits: 2 });
    }

    function cartSync(cartItem) {
        var lines = [], count = 0, total = 0;
        document.querySelectorAll(".ka-picker__row[data-dm]").forEach(function (row) {
            var qty = parseInt(row.dataset.qty || "0", 10);
            if (qty > 0) {
                lines.push({ dm: Number(row.dataset.dm), qty: qty });
                count += qty;
                total += qty * (Number(row.dataset.price) + Number(row.dataset.pack || 0));
            }
        });
        apex.item(cartItem).setValue(JSON.stringify(lines));
        var c = document.getElementById("ka-cart-count"), t = document.getElementById("ka-cart-total");
        if (c) { c.textContent = count === 0 ? "No dishes yet" : count + (count === 1 ? " dish" : " dishes") + " + delivery"; }
        if (t) { t.textContent = fmt(total); }
    }

    /* Put saved quantities back on the steppers (after a failed submit or a refresh). */
    function cartRestore(cartItem) {
        var lines = [];
        try { lines = JSON.parse(apex.item(cartItem).getValue() || "[]"); } catch (ignore) { lines = []; }
        lines.forEach(function (l) {
            var row = document.querySelector('.ka-picker__row[data-dm="' + Number(l.dm) + '"]');
            if (!row || !row.querySelector(".ka-qty__val")) { return; }
            var qty = Math.min(parseInt(row.dataset.max || "0", 10), Math.max(0, parseInt(l.qty, 10) || 0));
            row.dataset.qty = qty;
            row.querySelector(".ka-qty__val").textContent = qty;
            row.classList.toggle("has-qty", qty > 0);
        });
    }

    function cartInit(cartItem) {
        cartRestore(cartItem);
        if (document.body.dataset.kaCart) { cartSync(cartItem); return; }
        document.body.dataset.kaCart = "1";
        document.addEventListener("click", function (e) {
            var btn = e.target.closest(".js-qty");
            if (!btn) { return; }
            var row = btn.closest(".ka-picker__row");
            var max = parseInt(row.dataset.max || "0", 10);
            var qty = Math.min(max, Math.max(0, parseInt(row.dataset.qty || "0", 10) + Number(btn.dataset.step)));
            if (Number(btn.dataset.step) > 0 && qty === parseInt(row.dataset.qty || "0", 10) && qty === max) {
                apex.message.showErrors([{ type: "error", location: "page", message: "Only " + max + " left.", unsafe: false }]);
            }
            row.dataset.qty = qty;
            row.querySelector(".ka-qty__val").textContent = qty;
            row.classList.toggle("has-qty", qty > 0);
            cartSync(cartItem);
        });
        cartSync(cartItem);
    }

    /* ------------------------------------------------------------ Order board
       One-tap "next step" on a card, then refresh; auto-refresh every minute. */
    function boardInit(regionId, intervalSec) {
        var el = document.getElementById(regionId);
        if (!el || el.dataset.kaBoard) { return; }
        el.dataset.kaBoard = "1";
        el.addEventListener("click", function (e) {
            var btn = e.target.closest(".js-advance");
            if (!btn) { return; }
            e.preventDefault();
            var card = btn.closest(".ka-ocard");
            card.classList.add("is-busy");
            apex.server.process("ADVANCE", { x01: btn.dataset.id }, { dataType: "json" })
                .done(function (res) {
                    if (res && res.error) {
                        card.classList.remove("is-busy");
                        apex.message.showErrors([{ type: "error", location: "page", message: res.error, unsafe: false }]);
                    } else {
                        apex.message.showPageSuccess(res.message || "Updated");
                        apex.region(regionId).refresh();
                    }
                })
                .fail(function () { card.classList.remove("is-busy"); });
        });
        if (intervalSec) {
            setInterval(function () {
                if (document.visibilityState === "visible" && !document.querySelector(".ka-ocard.is-busy")) {
                    apex.region(regionId).refresh();
                }
            }, intervalSec * 1000);
        }
    }

    /* Print the current page (packing list, receipt). */
    function print() { window.print(); }

    /* ------------------------------------------------------------ Region actions
       One AJAX process per page handles every in-region control:
         .js-act    button  -> x01 = data-act, x02 = data-id (optional data-confirm)
         .js-assign select  -> x01 = data-kind (B building / O order), x02 = data-id, x03 = partner
         .js-route  button  -> x01 = ROUTE, x02 = partner; reply {text, phone} opens WhatsApp
       Replies: {message} | {error}. The region is refreshed after a change.
       opts.pageItems: items to send (e.g. "#P63_DATE,#P63_SLOT_ID"); opts.refresh: seconds. */
    function actInit(regionId, processName, opts) {
        var el = document.getElementById(regionId);
        opts = opts || {};
        if (!el || el.dataset.kaAct) { return; }
        el.dataset.kaAct = "1";

        function fail(msg) {
            apex.message.clearErrors();
            apex.message.showErrors([{ type: "error", location: "page", message: msg, unsafe: false }]);
        }

        function call(data, busyEl) {
            if (opts.pageItems) { data.pageItems = opts.pageItems; }
            if (busyEl) { busyEl.classList.add("is-busy"); busyEl.disabled = true; }
            return apex.server.process(processName, data, { dataType: "json" })
                .done(function (res) {
                    if (busyEl) { busyEl.classList.remove("is-busy"); busyEl.disabled = false; }
                    if (!res) { return; }
                    if (res.error) { fail(res.error); apex.region(regionId).refresh(); return; }
                    if (res.text) {
                        window.open("https://wa.me/" + (res.phone || "") + "?text=" + encodeURIComponent(res.text), "_blank", "noopener");
                        return;
                    }
                    apex.message.showPageSuccess(res.message || "Updated.");
                    apex.region(regionId).refresh();
                })
                .fail(function () {
                    if (busyEl) { busyEl.classList.remove("is-busy"); busyEl.disabled = false; }
                    fail("Could not reach the server. Check your internet and try again.");
                });
        }

        el.addEventListener("click", function (e) {
            var btn = e.target.closest(".js-act, .js-route");
            if (!btn || !el.contains(btn)) { return; }
            e.preventDefault();
            var data = btn.classList.contains("js-route")
                ? { x01: "ROUTE", x02: btn.dataset.id }
                : { x01: btn.dataset.act, x02: btn.dataset.id };
            if (btn.dataset.confirm) {
                apex.message.confirm(btn.dataset.confirm, function (ok) { if (ok) { call(data, btn); } });
            } else {
                call(data, btn);
            }
        });

        el.addEventListener("change", function (e) {
            var sel = e.target.closest("select.js-assign");
            if (!sel || sel.value === "MIXED") { return; }
            call({ x01: sel.dataset.kind, x02: sel.dataset.id, x03: sel.value }, sel);
        });

        if (opts.refresh) {
            setInterval(function () {
                if (document.visibilityState === "visible" && !el.querySelector(".is-busy")) {
                    apex.region(regionId).refresh();
                }
            }, opts.refresh * 1000);
        }
    }

    return { copy: copy, shareWhatsApp: shareWhatsApp, shareNative: shareNative,
             cartInit: cartInit, cartSync: cartSync, boardInit: boardInit, print: print,
             actInit: actInit };
})(apex);
