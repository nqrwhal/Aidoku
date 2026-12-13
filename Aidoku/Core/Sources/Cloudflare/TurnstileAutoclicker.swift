//
//  TurnstileAutoclicker.swift
//  Aidoku
//
//  Created by Skitty on 11/8/26.
//

import Foundation

enum TurnstileAutoclicker {
    static let script = #"""
    (function() {
        "use strict";
        var isChallengeFrame = /(^|\.)challenges\.cloudflare\.com$/.test(location.hostname) ||
            location.pathname.indexOf("/cdn-cgi/challenge-platform") !== -1;
        // The visible turnstile UI may be rendered in a nested about:srcdoc
        // frame. Its location is not on cloudflare's host, but its referrer is.
        if (!isChallengeFrame && location.protocol === "about:") {
            isChallengeFrame = document.referrer.indexOf("://challenges.cloudflare.com/") !== -1;
        }
        if (!isChallengeFrame) { return; }
        if (window.__aidokuAutoclick) { return; }
        window.__aidokuAutoclick = true;
        var capturedShadowRoots = [];
        if (window.Element && Element.prototype.attachShadow) {
            var nativeAttachShadow = Element.prototype.attachShadow;
            Element.prototype.attachShadow = function(options) {
                var root = nativeAttachShadow.call(this, options);
                capturedShadowRoots.push(root);
                return root;
            };
        }
        report("injected");

        function report(msg) {
            try {
                window.webkit.messageHandlers.aidokuCF.postMessage(msg);
            } catch (e) {}
        }

        function visible(el) {
            var s = window.getComputedStyle(el);
            if (!s || s.display === "none" || s.visibility === "hidden" || s.opacity === "0") {
                return false;
            }
            var r = el.getBoundingClientRect();
            return r.width > 4 && r.height > 4;
        }

        var selectors = [
            'input[type="checkbox"]',
            '[class*="ctp-checkbox"]',
            '[class*="checkbox-label"]'
        ];

        function findInRoot(root) {
            for (var i = 0; i < selectors.length; i++) {
                var els = root.querySelectorAll(selectors[i]);
                for (var j = 0; j < els.length; j++) {
                    if (visible(els[j])) { return els[j]; }
                    // Turnstile visually hides the actual input and
                    // renders a styled label as the interactive control.
                    if (els[j].tagName === "INPUT" && els[j].type === "checkbox") {
                        var label = els[j].closest("label");
                        if (label && visible(label)) { return label; }
                    }
                }
            }
            return null;
        }

        function findTarget() {
            var found = findInRoot(document);
            if (found) { return found; }
            for (var r = 0; r < capturedShadowRoots.length; r++) {
                found = findInRoot(capturedShadowRoots[r]);
                if (found) { return found; }
            }
            return null;
        }

        function tap(el) {
            var r = el.getBoundingClientRect();
            var x = r.left + r.width / 2 + (Math.random() - 0.5) * Math.min(10, r.width * 0.25);
            var y = r.top + r.height / 2 + (Math.random() - 0.5) * Math.min(10, r.height * 0.25);
            var base = {
                bubbles: true, cancelable: true, composed: true, view: window,
                clientX: x, clientY: y, screenX: x, screenY: y,
                button: 0, pointerId: 1, pointerType: "touch",
                isPrimary: true, width: 1, height: 1
            };
            var hover = Object.assign({}, base, { buttons: 0, pressure: 0 });
            var press = Object.assign({}, base, { buttons: 1, pressure: 0.5 });
            el.dispatchEvent(new PointerEvent("pointerover", hover));
            el.dispatchEvent(new PointerEvent("pointerenter", hover));
            el.dispatchEvent(new PointerEvent("pointermove", hover));
            el.dispatchEvent(new PointerEvent("pointerdown", press));
            el.dispatchEvent(new MouseEvent("mousedown", press));
            setTimeout(function() {
                el.dispatchEvent(new PointerEvent("pointerup", hover));
                el.dispatchEvent(new MouseEvent("mouseup", hover));
                el.dispatchEvent(new MouseEvent("click", hover));
                try { el.click(); } catch (e) {}
            }, 70 + Math.random() * 90);
        }

        var attempts = 0;
        var maxAttempts = 3;

        function attempt() {
            var el = findTarget();
            if (!el) { return; }
            attempts++;
            report("click:" + attempts);
            tap(el);
            setTimeout(function() {
                if (!findTarget()) {
                    report("solved");
                } else if (attempts < maxAttempts) {
                    attempt();
                } else {
                    report("gaveup");
                }
            }, 1200 + Math.random() * 600);
        }

        var ticks = 0;
        var poll = setInterval(function() {
            ticks++;
            if (findTarget()) {
                clearInterval(poll);
                setTimeout(attempt, 300 + Math.random() * 700);
            } else if (ticks > 24) {
                clearInterval(poll);
                report("noninteractive");
            }
        }, 250);
    })();
    """#
}
