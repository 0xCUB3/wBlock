// Shared by the document-start controller and direct page-world injection.
(function () {
    function noAutoplayGate(token, pageOrigin) {
        'use strict';

        if (pageOrigin && location.origin !== pageOrigin) return null;
        if (window.__wblockNoAutoplayGateActive) return null;
        window.__wblockNoAutoplayGateActive = true;

        var doc = document;
        var disabled = false;
        var unlocked = typeof WeakSet === 'function' ? new WeakSet() : null;

        try { doc.documentElement && doc.documentElement.setAttribute('data-wblock-no-autoplay-gate', '1'); } catch (e) {}

        function makeNotAllowed() {
            var msg = 'The play() request was interrupted because autoplay is disabled.';
            try {
                return new DOMException(msg, 'NotAllowedError');
            } catch (e) {
                var err = new Error(msg);
                err.name = 'NotAllowedError';
                return err;
            }
        }

        function isMedia(node) {
            return !!(node && (node.localName === 'video' || node.localName === 'audio'));
        }

        function isLiveStream(media) {
            try { return !!(media.srcObject && typeof media.srcObject.getTracks === 'function'); } catch (e) { return false; }
        }

        function isUnlocked(media) {
            if (disabled) return true;
            if (!media) return false;
            if (isLiveStream(media)) return true;
            try { if (media._wblockNoAutoplayUnlocked) return true; } catch (e) {}
            try { if (media.getAttribute && media.getAttribute('data-wblock-no-autoplay-unlocked') === '1') return true; } catch (e) {}
            return !!(unlocked && unlocked.has(media));
        }

        function unlock(media) {
            if (!isMedia(media)) return;
            try { media._wblockNoAutoplayUnlocked = true; } catch (e) {}
            try { media.setAttribute('data-wblock-no-autoplay-unlocked', '1'); } catch (e) {}
            if (unlocked) { try { unlocked.add(media); } catch (e) {} }
        }

        function disarm(media) {
            if (disabled || !isMedia(media) || isUnlocked(media)) return;
            var wanted = false;
            try { wanted = media.hasAttribute('autoplay') || media.getAttribute('data-wblock-no-autoplay') === 'autoplay'; } catch (e) {}
            try { media.autoplay = false; } catch (e) {}
            try { media.removeAttribute('autoplay'); } catch (e) {}
            try { media.setAttribute('data-wblock-no-autoplay', wanted ? 'autoplay' : '1'); } catch (e) {}
        }

        function pauseIfLocked(media) {
            if (disabled || !isMedia(media) || isUnlocked(media)) return;
            disarm(media);
            try { if (!media.paused) media.pause(); } catch (e) {}
        }

        function watchMedia(media) {
            if (!isMedia(media)) return;
            disarm(media);
            pauseIfLocked(media);
        }

        function scan(root) {
            if (disabled || !root) return;
            if (isMedia(root)) watchMedia(root);
            if (!root.querySelectorAll) return;
            var list = root.querySelectorAll('video, audio');
            for (var i = 0; i < list.length; i++) watchMedia(list[i]);
        }

        function eventPath(event) {
            try { if (typeof event.composedPath === 'function') return event.composedPath(); } catch (e) {}
            var path = [];
            for (var node = event.target; node; node = node.parentNode || node.host) path.push(node);
            return path;
        }

        function unlockFromEvent(event) {
            if (disabled || !event.isTrusted) return;
            var path = eventPath(event);
            var i;
            for (i = 0; i < path.length; i++) {
                if (isMedia(path[i])) { unlock(path[i]); return; }
            }
            for (var el = event.target, depth = 0; depth < 8 && el; depth++, el = el.parentElement || el.parentNode) {
                if (el === doc.body || el === doc.documentElement || el === doc) return;
                if (el.querySelectorAll) {
                    var list = el.querySelectorAll('video, audio');
                    if (list.length === 1) { unlock(list[0]); return; }
                    if (list.length > 1) return;
                }
            }
        }

        function isEditable(node) {
            if (!node) return false;
            try {
                if (node.isContentEditable) return true;
                return node.localName === 'input' || node.localName === 'textarea' || node.localName === 'select';
            } catch (e) { return false; }
        }

        function onKey(event) {
            var key = event.key;
            if (key !== ' ' && key !== 'k' && key !== 'K' && key !== 'MediaPlayPause') return;
            if (key !== 'MediaPlayPause') {
                var path = eventPath(event);
                for (var i = 0; i < path.length; i++) if (isEditable(path[i])) return;
                if (isEditable(event.target) || isEditable(doc.activeElement)) return;
            }
            unlockFromEvent(event);
        }

        function onPlayEvent(event) { pauseIfLocked(event.target); }

        try {
            var nativePlay = HTMLMediaElement.prototype.play;
            HTMLMediaElement.prototype.play = function () {
                if (isUnlocked(this)) return nativePlay.apply(this, arguments);
                disarm(this);
                try { if (!this.paused) this.pause(); } catch (e) {}
                return Promise.reject(makeNotAllowed());
            };
        } catch (e) {}

        try {
            var autoplayDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'autoplay');
            if (autoplayDesc && typeof autoplayDesc.set === 'function' && typeof autoplayDesc.get === 'function') {
                Object.defineProperty(HTMLMediaElement.prototype, 'autoplay', {
                    configurable: true,
                    enumerable: autoplayDesc.enumerable,
                    get: function () { return isUnlocked(this) ? autoplayDesc.get.call(this) : false; },
                    set: function (value) {
                        if (!isUnlocked(this) && value) {
                            autoplayDesc.set.call(this, false);
                            try { this.removeAttribute('autoplay'); } catch (e) {}
                            try { this.setAttribute('data-wblock-no-autoplay', 'autoplay'); } catch (e) {}
                            return;
                        }
                        autoplayDesc.set.call(this, value);
                    }
                });
            }
        } catch (e) {}

        try {
            var nativeCreateElement = Document.prototype.createElement;
            Document.prototype.createElement = function (name) {
                var el = nativeCreateElement.apply(this, arguments);
                if (typeof name === 'string' && /^(video|audio)$/i.test(name)) watchMedia(el);
                return el;
            };
        } catch (e) {}

        var roots = [];
        var observedRoots = typeof WeakSet === 'function' ? new WeakSet() : null;
        function onLoadStart(event) {
            var media = event.target;
            if (isMedia(media) && isLiveStream(media)) {
                try { if (media.getAttribute('data-wblock-no-autoplay') === 'autoplay') media.autoplay = true; } catch (e) {}
                return;
            }
            disarm(media);
        }

        function guardRoot(root) {
            if (!root || (observedRoots ? observedRoots.has(root) : root._wblockNoAutoplayObserved)) return;
            if (observedRoots) observedRoots.add(root);
            else root._wblockNoAutoplayObserved = true;
            roots.push(new WeakRef(root));
            try {
                root.addEventListener('loadstart', onLoadStart, true);
                root.addEventListener('play', onPlayEvent, true);
                root.addEventListener('playing', onPlayEvent, true);
            } catch (e) {}
        }

        try {
            var nativeAttachShadow = Element.prototype.attachShadow;
            if (nativeAttachShadow) {
                Element.prototype.attachShadow = function () {
                    var root = nativeAttachShadow.apply(this, arguments);
                    guardRoot(root);
                    return root;
                };
            }
        } catch (e) {}

        try {
            doc.addEventListener('wblock-no-autoplay-disable-' + token, function () { disabled = true; }, false);
            doc.addEventListener('wblock-no-autoplay-enable-' + token, function () {
                if (!disabled) return;
                disabled = false;
                roots = roots.filter(function (ref) {
                    var root = ref.deref();
                    if (root) scan(root.documentElement || root);
                    return !!root;
                });
            }, false);
        } catch (e) {}

        try {
            doc.addEventListener('pointerdown', unlockFromEvent, true);
            doc.addEventListener('touchstart', unlockFromEvent, true);
            doc.addEventListener('click', unlockFromEvent, true);
            doc.addEventListener('keydown', onKey, true);
        } catch (e) {}
        guardRoot(doc);
        scan(doc.documentElement);
        return null;
    }
    globalThis.__wblockNoAutoplayGate = noAutoplayGate;
})();
